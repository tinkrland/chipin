-- ============================================================================
-- chipin.build :: 0024 :: per-item escrow
-- ----------------------------------------------------------------------------
-- until now the ledger pooled at project level. a contribution credited
-- project:<id>:available, and money left through request_payout, which asks
-- only "is there balance" and never "is there balance for this thing". so
-- purpose-binding was recorded on the item and then not enforced by the money.
--
-- this migration moves the money to the item. a captured contribution credits
-- item:<id>:escrow, and it can only leave through request_disbursement, which
-- is bounded by that item's own escrow and by the item's route. a bucket
-- cannot be spent on another bucket, because there is no account in which they
-- share a balance.
--
-- what changes:
--   apply_payment_event   credits item escrow instead of project available
--   refund_contribution   debits item escrow, and may drive it negative
--   request_disbursement  new: per item, route-bound, idempotent
--   settle_disbursement   new: disbursed_pending -> platform:clearing
--   fail_disbursement     new: disbursed_pending -> escrow
--   request_payout        retired: it is the free-flow cash fund
--   project_available_minor  redefined as the sum of its items' escrows
-- ============================================================================

do $$ begin
  create type public.chipin_disbursement_destination as enum ('vendor', 'reimbursement');
exception when duplicate_object then null; end $$;

-- ----------------------------------------------------------------------------
-- the balance, per item
-- ----------------------------------------------------------------------------
create or replace function chipin.item_escrow_minor(p_item_id uuid)
returns bigint
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_currency text;
begin
  select p.currency into v_currency
  from public.resource_items i
  join public.projects p on p.id = i.project_id
  where i.id = p_item_id;

  if v_currency is null then
    raise exception 'item not found' using errcode = 'P0002';
  end if;

  -- never clamped: a refund after a disbursement is a real debt, and hiding it
  -- behind a zero would let the same money be spent twice.
  return chipin.account_balance_minor('item:' || p_item_id::text || ':escrow', v_currency);
end;
$$;

comment on function chipin.item_escrow_minor(uuid) is
  'unspent money held for one item. may go negative after a refund that follows a disbursement.';

-- ----------------------------------------------------------------------------
-- disbursements
-- ----------------------------------------------------------------------------
create table if not exists chipin.disbursements (
  id               uuid primary key default gen_random_uuid(),
  item_id          uuid not null references public.resource_items (id) on delete restrict,
  project_id       uuid not null references public.projects (id) on delete restrict,
  destination_kind public.chipin_disbursement_destination not null,
  destination_ref  text not null,
  amount_minor     bigint not null,
  currency         text not null,
  status           text not null default 'requested',
  idempotency_key  text not null,
  requested_by     uuid references public.profiles (id) on delete set null,
  requested_at     timestamptz not null default now(),
  settled_at       timestamptz,
  failure_reason   text,

  constraint disbursements_amount_positive check (amount_minor > 0),
  constraint disbursements_currency_format check (currency ~ '^[A-Z]{3}$'),
  constraint disbursements_status_valid check (status in ('requested', 'settled', 'failed', 'cancelled')),
  constraint disbursements_ref_present check (char_length(btrim(destination_ref)) between 1 and 500),
  -- a destination is a link or a vendor reference. if it is a link it is https,
  -- because a disbursement to an http address is a downgrade nobody asked for.
  constraint disbursements_ref_https check (
    destination_ref !~* '^https?://' or destination_ref ~* '^https://'
  ),
  constraint disbursements_once_per_key unique (item_id, idempotency_key)
);

create index if not exists disbursements_item_idx on chipin.disbursements (item_id);
create index if not exists disbursements_open_idx
  on chipin.disbursements (item_id) where status = 'requested';

-- ------------------------------------------------------------- immutability --
create or replace function chipin.guard_disbursement()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'disbursements are append-only' using errcode = '42501';
  end if;

  if new.item_id <> old.item_id
     or new.project_id <> old.project_id
     or new.amount_minor <> old.amount_minor
     or new.destination_kind <> old.destination_kind
     or new.destination_ref <> old.destination_ref
     or new.currency <> old.currency
     or new.idempotency_key <> old.idempotency_key then
    raise exception 'a disbursement request cannot be edited' using errcode = '42501';
  end if;

  if new.status = old.status then
    return new;
  end if;

  -- only a request moves, and only once. a settled or failed disbursement is
  -- history; reversing one is a new row, not an edit.
  if old.status <> 'requested' then
    raise exception 'a % disbursement cannot change status', old.status using errcode = '42501';
  end if;
  if new.status not in ('settled', 'failed', 'cancelled') then
    raise exception 'unknown disbursement status %', new.status using errcode = '22023';
  end if;
  if new.status = 'settled' and new.settled_at is null then
    new.settled_at := now();
  end if;

  return new;
end;
$$;

drop trigger if exists disbursements_guard on chipin.disbursements;
create trigger disbursements_guard
  before update or delete on chipin.disbursements
  for each row execute function chipin.guard_disbursement();

-- ---------------------------------------------------------- route -> money --
-- the route is not advisory. it decides which kind of destination an item's
-- money is allowed to reach at all, and two routes reach nowhere.
create or replace function chipin.destination_for_route(p_route public.chipin_disbursement_route)
returns public.chipin_disbursement_destination
language sql
immutable
as $$
  select case p_route
           when 'vendor_direct' then 'vendor'::public.chipin_disbursement_destination
           when 'reimbursement' then 'reimbursement'::public.chipin_disbursement_destination
           else null
         end;
$$;

comment on function chipin.destination_for_route(public.chipin_disbursement_route) is
  'vendor_direct pays a vendor, reimbursement pays the person back, refund_only and external pay nobody.';

-- ----------------------------------------------------------------------------
-- capture: money lands on the item
-- ----------------------------------------------------------------------------
create or replace function public.apply_payment_event(
  p_provider text,
  p_provider_event_id text,
  p_contribution_id uuid,
  p_provider_ref text default null,
  p_amount_minor bigint default null,
  p_payload jsonb default '{}'::jsonb
)
returns table (
  contribution_id uuid,
  contribution_status text,
  applied boolean,
  reason text,
  item_now_funded boolean
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_event_id uuid;
  v_c public.contributions;
  v_item public.resource_items;
  v_funded bigint;
  v_now_funded boolean := false;
  v_legs jsonb;
begin
  perform chipin.require_service_role();

  if p_provider is null or p_provider_event_id is null then
    raise exception 'provider and provider_event_id are required' using errcode = '22023';
  end if;

  insert into chipin.payment_events (
    provider, provider_event_id, contribution_id, kind, amount_minor, payload
  ) values (
    p_provider, p_provider_event_id, p_contribution_id, 'payment_succeeded', p_amount_minor,
    coalesce(p_payload, '{}'::jsonb)
  )
  on conflict (provider, provider_event_id) do nothing
  returning id into v_event_id;

  if v_event_id is null then
    return query select p_contribution_id,
                        (select c.status::text from public.contributions c where c.id = p_contribution_id),
                        false, 'duplicate_event'::text, false;
    return;
  end if;

  select * into v_c from public.contributions where id = p_contribution_id for update;

  if v_c.id is null then
    update chipin.payment_events
      set processed_at = now(), outcome = 'rejected', reason = 'contribution_not_found'
      where id = v_event_id;
    return query select p_contribution_id, null::text, false, 'contribution_not_found'::text, false;
    return;
  end if;

  if v_c.status = 'paid' then
    update chipin.payment_events
      set processed_at = now(), outcome = 'ignored', reason = 'already_paid'
      where id = v_event_id;
    return query select v_c.id, v_c.status::text, false, 'already_paid'::text, false;
    return;
  end if;

  if v_c.status <> 'pending' then
    update chipin.payment_events
      set processed_at = now(), outcome = 'rejected', reason = 'contribution_' || v_c.status::text
      where id = v_event_id;
    return query select v_c.id, v_c.status::text, false,
                        ('contribution_' || v_c.status::text)::text, false;
    return;
  end if;

  -- Exact capture only, against the TOTAL charged (which includes any fee
  -- cover). Under- or over-payment is a reconciliation job, not a partial
  -- credit.
  if p_amount_minor is not null and p_amount_minor <> v_c.total_charge_minor then
    update public.contributions
      set status = 'failed', failure_code = 'amount_mismatch'
      where id = v_c.id;

    update chipin.payment_events
      set processed_at = now(), outcome = 'rejected', reason = 'amount_mismatch'
      where id = v_event_id;

    perform chipin.emit_event(
      'contribution.failed', 'contribution', v_c.id,
      jsonb_build_object('reason', 'amount_mismatch',
                         'expected_minor', v_c.total_charge_minor,
                         'received_minor', p_amount_minor)
    );

    return query select v_c.id, 'failed'::text, false, 'amount_mismatch'::text, false;
    return;
  end if;

  update public.contributions
    set status = 'paid',
        paid_at = now(),
        provider = p_provider,
        provider_ref = p_provider_ref
    where id = v_c.id
    returning * into v_c;

  -- Cash in is the total charged. The project is credited the value of the
  -- units; the fee cover is chipin's, because it exists to absorb processing.
  v_legs := jsonb_build_array(
    jsonb_build_object('account', 'platform:clearing',
                       'direction', 'debit',
                       'amount_minor', v_c.total_charge_minor),
    jsonb_build_object('account', 'item:' || v_c.item_id::text || ':escrow',
                       'direction', 'credit',
                       'amount_minor', v_c.amount_minor)
  );

  if v_c.fee_cover_minor > 0 then
    v_legs := v_legs || jsonb_build_array(
      jsonb_build_object('account', 'platform:fees',
                         'direction', 'credit',
                         'amount_minor', v_c.fee_cover_minor)
    );
  end if;

  perform chipin.post_ledger_split(
    'contribution'::public.chipin_ledger_txn_kind,
    v_c.id,
    v_c.project_id,
    v_c.currency,
    'contribution captured',
    v_legs
  );

  update chipin.payment_events
    set processed_at = now(), outcome = 'applied'
    where id = v_event_id;

  perform chipin.emit_event(
    'contribution.paid', 'contribution', v_c.id,
    jsonb_build_object(
      'item_id', v_c.item_id,
      'project_id', v_c.project_id,
      'qty_scaled', v_c.qty_scaled,
      'amount_minor', v_c.amount_minor,
      'fee_cover_minor', v_c.fee_cover_minor,
      'currency', v_c.currency,
      'is_anonymous', v_c.is_anonymous
    )
  );

  -- Promote the item the moment its target is met.
  select * into v_item from public.resource_items where id = v_c.item_id for update;
  v_funded := chipin.qty_funded(v_c.item_id);

  if v_item.status = 'open' and v_funded >= v_item.qty_target_scaled then
    update public.resource_items set status = 'funded' where id = v_item.id;
    v_now_funded := true;

    perform chipin.emit_event(
      'item.funded', 'resource_item', v_item.id,
      jsonb_build_object(
        'project_id', v_item.project_id,
        'qty_funded_scaled', v_funded,
        'qty_target_scaled', v_item.qty_target_scaled,
        'amount_funded_minor', chipin.amount_funded(v_item.id),
        'currency', v_c.currency
      )
    );
  end if;

  return query select v_c.id, v_c.status::text, true, null::text, v_now_funded;
end;
$$;
-- ----------------------------------------------------------------------------
-- refund: money leaves the same item, and may overdraw it
-- ----------------------------------------------------------------------------
create or replace function public.refund_contribution(
  p_contribution_id uuid,
  p_reason text default null
)
returns public.contributions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_c public.contributions;
  v_item public.resource_items;
  v_legs jsonb;
begin
  perform chipin.require_service_role();

  select * into v_c from public.contributions where id = p_contribution_id for update;

  if v_c.id is null then
    raise exception 'contribution not found' using errcode = 'P0002';
  end if;
  if v_c.status <> 'paid' then
    raise exception 'only paid contributions can be refunded (current: %)', v_c.status
      using errcode = '22023';
  end if;

  update public.contributions
    set status = 'refunded', refunded_at = now(), failure_code = p_reason
    where id = v_c.id
    returning * into v_c;

  v_legs := jsonb_build_array(
    jsonb_build_object('account', 'item:' || v_c.item_id::text || ':escrow',
                       'direction', 'debit',
                       'amount_minor', v_c.amount_minor),
    jsonb_build_object('account', 'platform:clearing',
                       'direction', 'credit',
                       'amount_minor', v_c.total_charge_minor)
  );

  if v_c.fee_cover_minor > 0 then
    v_legs := v_legs || jsonb_build_array(
      jsonb_build_object('account', 'platform:fees',
                         'direction', 'debit',
                         'amount_minor', v_c.fee_cover_minor)
    );
  end if;

  perform chipin.post_ledger_split(
    'refund'::public.chipin_ledger_txn_kind,
    v_c.id,
    v_c.project_id,
    v_c.currency,
    coalesce(p_reason, 'refund'),
    v_legs
  );

  perform chipin.emit_event(
    'contribution.refunded', 'contribution', v_c.id,
    jsonb_build_object(
      'item_id', v_c.item_id,
      'amount_minor', v_c.amount_minor,
      'fee_cover_minor', v_c.fee_cover_minor,
      'currency', v_c.currency,
      'reason', p_reason
    )
  );

  select * into v_item from public.resource_items where id = v_c.item_id for update;
  if v_item.status = 'funded' and chipin.qty_funded(v_item.id) < v_item.qty_target_scaled then
    update public.resource_items set status = 'open' where id = v_item.id;
    perform chipin.emit_event(
      'item.reopened', 'resource_item', v_item.id,
      jsonb_build_object('project_id', v_item.project_id,
                         'qty_funded_scaled', chipin.qty_funded(v_item.id),
                         'qty_target_scaled', v_item.qty_target_scaled)
    );
  end if;

  return v_c;
end;
$$;
-- ----------------------------------------------------------------------------
-- request: money leaves one item, to the one kind of place that item may reach
-- ----------------------------------------------------------------------------
create or replace function public.request_disbursement(
  p_item_id uuid,
  p_destination_kind public.chipin_disbursement_destination,
  p_destination_ref text,
  p_amount_minor bigint,
  p_idempotency_key text
)
returns chipin.disbursements
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid      uuid := auth.uid();
  v_item     public.resource_items;
  v_proj     public.projects;
  v_expected public.chipin_disbursement_destination;
  v_existing chipin.disbursements;
  v_escrow   bigint;
  v_row      chipin.disbursements;
begin
  if v_uid is null then
    raise exception 'sign in to request a disbursement' using errcode = '42501';
  end if;
  if p_amount_minor is null or p_amount_minor <= 0 then
    raise exception 'amount must be positive' using errcode = '22023';
  end if;
  if p_idempotency_key is null or char_length(p_idempotency_key) < 8 then
    raise exception 'idempotency_key must be at least 8 characters' using errcode = '22023';
  end if;

  select * into v_item from public.resource_items where id = p_item_id for update;
  if v_item.id is null then
    raise exception 'item not found' using errcode = 'P0002';
  end if;

  select * into v_proj from public.projects where id = v_item.project_id;
  if v_proj.owner_id <> v_uid then
    raise exception 'only the owner can request a disbursement' using errcode = '42501';
  end if;

  -- the replay is answered before the route and balance checks. a retry of a
  -- request that already moved money must not be refused because the escrow it
  -- emptied is now short.
  select * into v_existing from chipin.disbursements
  where item_id = p_item_id and idempotency_key = p_idempotency_key;

  if v_existing.id is not null then
    if v_existing.amount_minor <> p_amount_minor
       or v_existing.destination_kind <> p_destination_kind then
      raise exception 'idempotency_key was used for a different disbursement' using errcode = '22023';
    end if;
    return v_existing;
  end if;

  v_expected := chipin.destination_for_route(v_item.disbursement_route);

  if v_expected is null then
    raise exception 'a % bucket never holds chipin money, so there is nothing to disburse',
      v_item.disbursement_route using errcode = '22023';
  end if;
  if p_destination_kind is distinct from v_expected then
    raise exception 'a % bucket pays a %, not a %',
      v_item.disbursement_route, v_expected, p_destination_kind using errcode = '22023';
  end if;

  -- reimbursement pays the person, so it needs somewhere to pay them. a vendor
  -- payment does not: chipin pays the vendor directly, never the builder's
  -- account. this is why the two destinations are not interchangeable.
  if p_destination_kind = 'reimbursement'
     and coalesce((select pr.connect_payouts_enabled from public.profiles pr where pr.id = v_uid), false) = false then
    raise exception 'finish Stripe onboarding before requesting a reimbursement'
      using errcode = '22023';
  end if;

  -- the bound is this item's own escrow, not the project's. that is the whole
  -- point: there is no shared pot to borrow from.
  v_escrow := chipin.item_escrow_minor(p_item_id);
  if p_amount_minor > v_escrow then
    raise exception 'only % % is held for this item', v_escrow, v_proj.currency
      using errcode = '22023';
  end if;

  insert into chipin.disbursements (
    item_id, project_id, destination_kind, destination_ref, amount_minor,
    currency, status, idempotency_key, requested_by
  ) values (
    p_item_id, v_item.project_id, p_destination_kind, btrim(p_destination_ref), p_amount_minor,
    v_proj.currency, 'requested', p_idempotency_key, v_uid
  )
  returning * into v_row;

  perform chipin.post_ledger(
    'payout'::public.chipin_ledger_txn_kind,
    null::uuid,
    v_item.project_id,
    v_proj.currency,
    'disbursement requested ' || v_row.id::text,
    'item:' || p_item_id::text || ':escrow',
    'item:' || p_item_id::text || ':disbursed_pending',
    p_amount_minor
  );

  perform chipin.emit_event(
    'disbursement.requested', 'disbursement', v_row.id,
    jsonb_build_object(
      'item_id', p_item_id,
      'project_id', v_item.project_id,
      'amount_minor', p_amount_minor,
      'currency', v_proj.currency,
      'destination_kind', p_destination_kind
    )
  );

  return v_row;
end;
$$;

-- ----------------------------------------------------------------------------
-- settle and fail: the worker's two endings, mirroring the payout legs
-- ----------------------------------------------------------------------------
create or replace function public.settle_disbursement(
  p_disbursement_id uuid,
  p_provider_ref text default null
)
returns chipin.disbursements
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row chipin.disbursements;
begin
  perform chipin.require_service_role();

  select * into v_row from chipin.disbursements where id = p_disbursement_id for update;
  if v_row.id is null then
    raise exception 'disbursement not found' using errcode = 'P0002';
  end if;
  if v_row.status <> 'requested' then
    raise exception 'only a requested disbursement can settle (current: %)', v_row.status
      using errcode = '22023';
  end if;

  update chipin.disbursements
    set status = 'settled', settled_at = now(), failure_reason = null
    where id = v_row.id
    returning * into v_row;

  perform chipin.post_ledger(
    'payout'::public.chipin_ledger_txn_kind,
    null::uuid,
    v_row.project_id,
    v_row.currency,
    'disbursement settled ' || v_row.id::text || coalesce(' ' || p_provider_ref, ''),
    'item:' || v_row.item_id::text || ':disbursed_pending',
    'platform:clearing',
    v_row.amount_minor
  );

  perform chipin.emit_event(
    'disbursement.settled', 'disbursement', v_row.id,
    jsonb_build_object(
      'item_id', v_row.item_id,
      'project_id', v_row.project_id,
      'amount_minor', v_row.amount_minor,
      'currency', v_row.currency,
      'provider_ref', p_provider_ref
    )
  );

  return v_row;
end;
$$;

create or replace function public.fail_disbursement(
  p_disbursement_id uuid,
  p_reason text default null
)
returns chipin.disbursements
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row chipin.disbursements;
begin
  perform chipin.require_service_role();

  select * into v_row from chipin.disbursements where id = p_disbursement_id for update;
  if v_row.id is null then
    raise exception 'disbursement not found' using errcode = 'P0002';
  end if;
  if v_row.status <> 'requested' then
    raise exception 'only a requested disbursement can fail (current: %)', v_row.status
      using errcode = '22023';
  end if;

  update chipin.disbursements
    set status = 'failed', failure_reason = nullif(btrim(p_reason), '')
    where id = v_row.id
    returning * into v_row;

  -- the money goes back to the item it was raised for, never to a project pot.
  perform chipin.post_ledger(
    'payout'::public.chipin_ledger_txn_kind,
    null::uuid,
    v_row.project_id,
    v_row.currency,
    'disbursement failed ' || v_row.id::text,
    'item:' || v_row.item_id::text || ':disbursed_pending',
    'item:' || v_row.item_id::text || ':escrow',
    v_row.amount_minor
  );

  perform chipin.emit_event(
    'disbursement.failed', 'disbursement', v_row.id,
    jsonb_build_object(
      'item_id', v_row.item_id,
      'project_id', v_row.project_id,
      'amount_minor', v_row.amount_minor,
      'currency', v_row.currency,
      'reason', p_reason
    )
  );

  return v_row;
end;
$$;

-- ----------------------------------------------------------------------------
-- request_payout is retired
-- ----------------------------------------------------------------------------
-- 0015 was a free-flow cash fund: withdraw whatever the project has, spend it
-- on anything. that is the product decision this slice reverses, so the door is
-- closed rather than left ajar next to the new one.
create or replace function public.request_payout(
  p_project_id uuid,
  p_amount_minor bigint,
  p_idempotency_key text
)
returns public.payouts
language plpgsql
security definer
set search_path = ''
as $$
begin
  raise exception 'payouts are retired: money leaves per item through request_disbursement()'
    using errcode = '0A000';
end;
$$;

-- ----------------------------------------------------------------------------
-- the project balance is now a sum, not an account
-- ----------------------------------------------------------------------------
-- project:<id>:available receives no new credits after this migration. the
-- function keeps its name and meaning (unspent money for this project) by
-- summing the items, so v_project_balance stays truthful instead of reading 0.
create or replace function chipin.project_available_minor(p_project_id uuid)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(chipin.item_escrow_minor(i.id)), 0)::bigint
  from public.resource_items i
  where i.project_id = p_project_id;
$$;

comment on function chipin.project_available_minor(uuid) is
  'unspent money across the project''s items. since 0024 this is the sum of item escrows, not a ledger account.';

-- ----------------------------------------------------------------------------
-- what a client can read
-- ----------------------------------------------------------------------------
create or replace view public.v_item_escrow as
select
  i.id                                                        as item_id,
  i.project_id,
  p.slug                                                      as project_slug,
  i.title,
  i.gift_kind,
  i.disbursement_route,
  p.currency,
  chipin.item_escrow_minor(i.id)                              as escrow_minor,
  coalesce(sum(d.amount_minor) filter (where d.status in ('requested', 'settled')), 0)
                                                              as committed_minor,
  coalesce(sum(d.amount_minor) filter (where d.status = 'settled'), 0)
                                                              as settled_minor
from public.resource_items i
join public.projects p on p.id = i.project_id
left join chipin.disbursements d on d.item_id = i.id
where p.status <> 'draft'
group by i.id, i.project_id, p.slug, i.title, i.gift_kind, i.disbursement_route, p.currency;

-- ----------------------------------------------------------------------------
-- privileges
-- ----------------------------------------------------------------------------
revoke all on function chipin.item_escrow_minor(uuid) from public, anon, authenticated;
grant execute on function chipin.item_escrow_minor(uuid) to service_role;

revoke all on function public.request_disbursement(
  uuid, public.chipin_disbursement_destination, text, bigint, text) from public, anon, authenticated;
grant execute on function public.request_disbursement(
  uuid, public.chipin_disbursement_destination, text, bigint, text) to authenticated;

revoke all on function public.settle_disbursement(uuid, text) from public, anon, authenticated;
grant execute on function public.settle_disbursement(uuid, text) to service_role;

revoke all on function public.fail_disbursement(uuid, text) from public, anon, authenticated;
grant execute on function public.fail_disbursement(uuid, text) to service_role;

revoke all on chipin.disbursements from anon, authenticated;

grant select on public.v_item_escrow to anon, authenticated;
