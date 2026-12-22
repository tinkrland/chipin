-- ============================================================================
-- chipin.build :: 0010 :: minimum checkout, fee cover, capacity reservations
-- ----------------------------------------------------------------------------
-- Two holes, one migration.
--
-- 1. FEE FLOOR. A $1 chip-in loses 32.9% to 2.9% + 30c. The product thesis is
--    that small contributions matter, so the platform has to decide how small
--    is too small, and let a backer opt into covering the fee instead.
--
-- 2. CAPACITY. start_contribution() checked remaining units but reserved
--    nothing, so two concurrent quotes could both pass and both pay for the
--    last two units. The fix is not a check at capture time, it is reserving
--    at quote time: a pending contribution IS a reservation.
--
--      funded + reserved <= target   is maintained by start_contribution()
--
--    A capture only moves a row from pending to paid, which leaves that sum
--    unchanged. So capture cannot oversell, and needs no capacity check of its
--    own. The invariant does the work.
-- ============================================================================

-- ============================================================================
-- Settings
-- ----------------------------------------------------------------------------
-- One row, enforced. Tunable without a migration, which matters because the
-- right floor is a product question, not a schema question.
--
-- The default floor is 200 minor units ($2.00). At that size processing takes
-- ~17.9%, which is steep but survivable, and it still allows half an hour of a
-- $4.00 GPU. Lower it to 100 if $1 chip-ins matter more than margin, and read
-- the effective rate off the table in docs/spec-review.md first.
--
-- Known simplification: the floor is expressed in minor units, so it assumes a
-- single currency in practice. Multi-currency platforms need one row per
-- currency, which is a small change to this table and none to its callers.
-- ============================================================================
create table if not exists chipin.settings (
  id                          boolean primary key default true,
  min_checkout_minor          integer not null default 200,
  fee_cover_enabled           boolean not null default true,
  processing_fee_bps          integer not null default 290,
  processing_fee_fixed_minor  integer not null default 30,
  updated_at                  timestamptz not null default now(),

  constraint settings_single_row check (id),
  constraint settings_min_valid  check (min_checkout_minor >= 0),
  constraint settings_bps_valid  check (processing_fee_bps between 0 and 5000),
  constraint settings_fixed_valid check (processing_fee_fixed_minor >= 0)
);

insert into chipin.settings (id) values (true) on conflict (id) do nothing;

comment on table chipin.settings is
  'Platform money configuration. One row. Not exposed through the API.';

-- ---------------------------------------------------------------------------
-- Ceiling division, for gross-up. Companion to div_round_half_up.
-- ---------------------------------------------------------------------------
create or replace function chipin.div_ceil(p_numerator bigint, p_denominator bigint)
returns bigint
language sql
immutable
strict
set search_path = ''
as $$
  select (p_numerator + p_denominator - 1) / p_denominator;
$$;

comment on function chipin.div_ceil(bigint, bigint) is
  'Ceiling division for non-negative numerator and positive denominator.';

-- ---------------------------------------------------------------------------
-- Gross-up: what must be charged so that AFTER the processor takes its cut,
-- exactly p_net_minor remains.
--
--   net = gross - (gross * bps / 10000 + fixed)
--   gross = ceil((net + fixed) * 10000 / (10000 - bps))
--
-- Rounded up, never down: the platform eats a rounding cent before a backer
-- under-covers by one.
-- ---------------------------------------------------------------------------
create or replace function chipin.gross_up_minor(p_net_minor bigint)
returns bigint
language sql
stable
set search_path = ''
as $$
  select case
    when p_net_minor is null or p_net_minor <= 0 then null
    else chipin.div_ceil(
      (p_net_minor + s.processing_fee_fixed_minor) * 10000,
      (10000 - s.processing_fee_bps)::bigint
    )
  end
  from chipin.settings s
  where s.id;
$$;

create or replace function chipin.fee_cover_minor(p_net_minor bigint)
returns bigint
language sql
stable
set search_path = ''
as $$
  select coalesce(greatest(0, chipin.gross_up_minor(p_net_minor) - p_net_minor), 0);
$$;

comment on function chipin.fee_cover_minor(bigint) is
  'Extra amount a backer must pay on top of p_net_minor for the project to still receive p_net_minor.';

create or replace function chipin.min_checkout_minor()
returns integer
language sql
stable
set search_path = ''
as $$
  select s.min_checkout_minor from chipin.settings s where s.id;
$$;

-- ---------------------------------------------------------------------------
-- What a client needs to know before showing a Chip In button.
-- Safe for anon: configuration, no secrets, no personal data.
-- ---------------------------------------------------------------------------
create or replace function public.checkout_terms()
returns table (
  min_checkout_minor integer,
  fee_cover_enabled boolean,
  processing_fee_bps integer,
  processing_fee_fixed_minor integer
)
language sql
stable
security definer
set search_path = ''
as $$
  select s.min_checkout_minor,
         s.fee_cover_enabled,
         s.processing_fee_bps,
         s.processing_fee_fixed_minor
  from chipin.settings s
  where s.id;
$$;

comment on function public.checkout_terms() is
  'Minimum contribution and fee-cover parameters, so the UI can warn before a backer hits the floor.';

-- ============================================================================
-- Contributions: the fee-cover leg
-- ----------------------------------------------------------------------------
-- amount_minor stays exactly what it always was: the value credited to the
-- item. Progress maths, the ledger split and every existing view are untouched
-- by the existence of a fee cover.
--
-- total_charge_minor is GENERATED, so it can never disagree with its parts.
-- That is the column the payment provider charges.
-- ============================================================================
alter table public.contributions
  add column if not exists fee_cover_minor integer not null default 0;

do $$ begin
  alter table public.contributions
    add constraint contributions_fee_cover_valid check (fee_cover_minor >= 0);
exception when duplicate_object then null; end $$;

alter table public.contributions
  add column if not exists total_charge_minor integer
    generated always as (amount_minor + fee_cover_minor) stored;

comment on column public.contributions.amount_minor is
  'Value credited to the item. Excludes any fee cover.';
comment on column public.contributions.fee_cover_minor is
  'Extra charged to the backer so the project still receives amount_minor after processing.';
comment on column public.contributions.total_charge_minor is
  'What the provider must capture. Generated: amount_minor + fee_cover_minor.';

-- Freeze the fee cover with the rest of the quoted economics.
create or replace function chipin.guard_contribution_immutable()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  -- NB: contributor_scope is a STORED GENERATED column and is still NULL
  -- inside a BEFORE trigger, so identity is guarded on its inputs instead.
  -- A transition to NULL is allowed on purpose: it is how ON DELETE SET NULL
  -- scrubs a deleted profile without blocking the delete.
  if new.item_id          is distinct from old.item_id
  or new.project_id       is distinct from old.project_id
  or new.qty_scaled       is distinct from old.qty_scaled
  or new.amount_minor     is distinct from old.amount_minor
  or new.fee_cover_minor  is distinct from old.fee_cover_minor
  or new.currency         is distinct from old.currency
  or new.idempotency_key  is distinct from old.idempotency_key
  or new.created_at       is distinct from old.created_at
  or (new.contributor_id    is not null and new.contributor_id    is distinct from old.contributor_id)
  or (new.contributor_email is not null and new.contributor_email is distinct from old.contributor_email) then
    raise exception 'quoted contribution economics are immutable (id %)', old.id
      using errcode = '23514';
  end if;

  if old.provider_session_id is not null
     and new.provider_session_id is distinct from old.provider_session_id then
    raise exception 'checkout session id is set once (contribution %)', old.id
      using errcode = '23514';
  end if;

  return new;
end;
$$;

-- ============================================================================
-- Reservations
-- ----------------------------------------------------------------------------
-- A pending contribution holds its units until it is paid, fails, or expires.
-- A row with a live checkout is held by the provider, not by its quote clock.
-- ============================================================================
create or replace function chipin.qty_reserved(p_item_id uuid)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(c.qty_scaled), 0)
  from public.contributions c
  where c.item_id = p_item_id
    and c.status = 'pending'
    and (c.provider_session_id is not null or c.quote_expires_at > now());
$$;

comment on function chipin.qty_reserved(uuid) is
  'Units held by pending contributions that could still be paid.';

-- ============================================================================
-- Multi-leg ledger posting
-- ----------------------------------------------------------------------------
-- post_ledger() writes one debit and one credit. A captured payment with a fee
-- cover has three legs. Same guarantees: validated before insert, and the
-- deferred balance trigger checks again at commit.
-- ============================================================================
create or replace function chipin.post_ledger_split(
  p_kind public.chipin_ledger_txn_kind,
  p_contribution_id uuid,
  p_project_id uuid,
  p_currency text,
  p_memo text,
  p_legs jsonb
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_txn    uuid;
  v_debit  bigint;
  v_credit bigint;
begin
  if p_legs is null
     or jsonb_typeof(p_legs) <> 'array'
     or jsonb_array_length(p_legs) = 0 then
    raise exception 'ledger legs must be a non-empty array' using errcode = '22023';
  end if;

  select
    coalesce(sum((l ->> 'amount_minor')::bigint) filter (where l ->> 'direction' = 'debit'), 0),
    coalesce(sum((l ->> 'amount_minor')::bigint) filter (where l ->> 'direction' = 'credit'), 0)
    into v_debit, v_credit
  from jsonb_array_elements(p_legs) l;

  if v_debit <= 0 or v_debit <> v_credit then
    raise exception 'ledger legs must balance and be positive: debits=% credits=%',
      v_debit, v_credit
      using errcode = '23514';
  end if;

  insert into chipin.ledger_transactions (kind, contribution_id, project_id, currency, memo)
  values (p_kind, p_contribution_id, p_project_id, p_currency, p_memo)
  returning id into v_txn;

  insert into chipin.ledger_entries (transaction_id, account_code, direction, amount_minor, currency)
  select v_txn,
         l ->> 'account',
         (l ->> 'direction')::public.chipin_ledger_direction,
         (l ->> 'amount_minor')::bigint,
         p_currency
  from jsonb_array_elements(p_legs) l;

  return v_txn;
end;
$$;

comment on function chipin.post_ledger_split(
  public.chipin_ledger_txn_kind, uuid, uuid, text, text, jsonb
) is
  'Double-entry posting for transactions with more than two legs. Refuses unbalanced input.';

-- ============================================================================
-- RPC: start_contribution (v2)
-- ----------------------------------------------------------------------------
-- Adds the floor, the optional fee cover, and reservation-aware capacity.
-- The signature changes, so the old one is dropped and grants are reapplied
-- below. Callers passing three arguments are unaffected.
-- ============================================================================
drop function if exists public.start_contribution(uuid, bigint, text, text, boolean, text);

create or replace function public.start_contribution(
  p_item_id uuid,
  p_qty_scaled bigint,
  p_idempotency_key text,
  p_message text default null,
  p_is_anonymous boolean default false,
  p_contributor_email text default null,
  p_cover_fees boolean default false
)
returns public.contributions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_email text := lower(nullif(btrim(p_contributor_email), ''));
  v_scope text;
  v_existing public.contributions;
  v_row public.contributions;
  v_item record;
  v_settings chipin.settings;
  v_funded bigint;
  v_reserved bigint;
  v_available bigint;
  v_amount bigint;
  v_cover integer := 0;
begin
  if p_idempotency_key is null or char_length(p_idempotency_key) < 8 then
    raise exception 'idempotency_key must be at least 8 characters' using errcode = '22023';
  end if;
  if p_qty_scaled is null or p_qty_scaled <= 0 then
    raise exception 'qty_scaled must be a positive integer' using errcode = '22023';
  end if;

  if v_uid is not null and not exists (select 1 from public.profiles where id = v_uid) then
    raise exception 'create a profile before contributing' using errcode = '42501';
  end if;

  v_scope := coalesce(v_uid::text, v_email);
  if v_scope is null then
    raise exception 'a signed-in user or an email is required' using errcode = '22023';
  end if;

  -- Idempotent replay: same key, same contributor, same row.
  select * into v_existing
  from public.contributions
  where contributor_scope = v_scope
    and idempotency_key = p_idempotency_key;
  if v_existing.id is not null then
    return v_existing;
  end if;

  select * into v_settings from chipin.settings where id;

  -- Serialize on the item row so two simultaneous backers cannot both take
  -- the last remaining units. Every read below happens after this lock, so it
  -- sees the other transaction's committed pending row.
  select i.*,
         p.status         as project_status,
         p.currency       as project_currency,
         p.owner_id       as project_owner_id,
         p.allow_overflow as project_allow_overflow
    into v_item
  from public.resource_items i
  join public.projects p on p.id = i.project_id
  where i.id = p_item_id
  for update of i;

  if v_item.id is null then
    raise exception 'resource item not found' using errcode = 'P0002';
  end if;

  if v_item.project_status = 'draft'
     and (v_uid is null or v_uid <> v_item.project_owner_id) then
    raise exception 'project is not published' using errcode = '42501';
  end if;

  if v_item.project_status not in ('live', 'paused') then
    raise exception 'project is % and is not accepting contributions', v_item.project_status
      using errcode = '22023';
  end if;

  if v_item.status <> 'open' then
    raise exception 'item is % and is not accepting contributions', v_item.status
      using errcode = '22023';
  end if;

  -- Capacity is funded + already reserved, not just funded.
  v_funded    := chipin.qty_funded(p_item_id);
  v_reserved  := chipin.qty_reserved(p_item_id);
  v_available := greatest(0, v_item.qty_target_scaled - v_funded - v_reserved);

  if p_qty_scaled > v_available and not v_item.project_allow_overflow then
    raise exception 'only % of % remaining on this item (% funded, % held by other checkouts)',
      v_available, v_item.qty_target_scaled, v_funded, v_reserved
      using errcode = '22023';
  end if;

  v_amount := greatest(1, chipin.quote_minor(v_item.unit_price_minor, p_qty_scaled, v_item.unit_scale));

  -- The floor protects the net, not the gross: a fee cover must not be a way
  -- to sneak a sub-minimum contribution through.
  if v_amount < v_settings.min_checkout_minor then
    raise exception 'the minimum contribution is % % (this quote is % %)',
      v_settings.min_checkout_minor, v_item.project_currency,
      v_amount, v_item.project_currency
      using errcode = '22023';
  end if;

  if coalesce(p_cover_fees, false) and v_settings.fee_cover_enabled then
    v_cover := chipin.fee_cover_minor(v_amount)::integer;
  end if;

  insert into public.contributions (
    project_id, item_id, contributor_id, contributor_email, is_anonymous,
    qty_scaled, amount_minor, fee_cover_minor, currency, status, idempotency_key,
    quote_expires_at, message
  ) values (
    v_item.project_id, p_item_id, v_uid, v_email, coalesce(p_is_anonymous, false),
    p_qty_scaled, v_amount, v_cover, v_item.project_currency, 'pending', p_idempotency_key,
    now() + interval '30 minutes', nullif(btrim(p_message), '')
  )
  returning * into v_row;

  perform chipin.emit_event(
    'contribution.pending',
    'contribution',
    v_row.id,
    jsonb_build_object(
      'item_id', v_row.item_id,
      'project_id', v_row.project_id,
      'qty_scaled', v_row.qty_scaled,
      'amount_minor', v_row.amount_minor,
      'fee_cover_minor', v_row.fee_cover_minor,
      'total_charge_minor', v_row.total_charge_minor,
      'currency', v_row.currency
    )
  );

  return v_row;
end;
$$;

-- ============================================================================
-- RPC: apply_payment_event (v2)
-- ----------------------------------------------------------------------------
-- Now compares the captured amount against total_charge_minor, and splits the
-- ledger three ways when a fee cover was charged.
-- ============================================================================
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
    jsonb_build_object('account', 'project:' || v_c.project_id::text || ':available',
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

-- ============================================================================
-- RPC: refund_contribution (v2)
-- ----------------------------------------------------------------------------
-- Symmetric reversal: the project gives back the unit value, chipin gives back
-- the fee cover it kept, and clearing returns the full charge.
-- ============================================================================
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
    jsonb_build_object('account', 'project:' || v_c.project_id::text || ':available',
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

-- ============================================================================
-- Views: show reservations, and surface the one thing that should be impossible
-- ============================================================================
create or replace view chipin.v_item_progress
with (security_invoker = false) as
select
  i.id                                  as item_id,
  i.project_id,
  p.slug                                as project_slug,
  p.title                               as project_title,
  p.status                              as project_status,
  p.currency,
  p.allow_overflow,
  i.position,
  i.title,
  i.description,
  i.unit_label,
  i.unit_scale,
  i.unit_price_minor,
  i.qty_target_scaled,
  i.status                              as item_status,
  coalesce(f.qty_funded_scaled, 0)      as qty_funded_scaled,
  coalesce(f.amount_funded_minor, 0)    as amount_funded_minor,
  coalesce(f.backer_count, 0)           as backer_count,
  greatest(0, i.qty_target_scaled - coalesce(f.qty_funded_scaled, 0)) as qty_remaining_scaled,
  chipin.progress_bp(coalesce(f.qty_funded_scaled, 0), i.qty_target_scaled) as progress_bp,
  chipin.quote_minor(i.unit_price_minor, i.qty_target_scaled, i.unit_scale) as amount_target_minor,
  i.created_at,
  i.updated_at,
  coalesce(r.qty_reserved_scaled, 0)    as qty_reserved_scaled,
  greatest(
    0,
    i.qty_target_scaled - coalesce(f.qty_funded_scaled, 0) - coalesce(r.qty_reserved_scaled, 0)
  )                                     as qty_available_scaled
from public.resource_items i
join public.projects p on p.id = i.project_id
left join (
  select
    c.item_id,
    sum(c.qty_scaled)::bigint             as qty_funded_scaled,
    sum(c.amount_minor)::bigint           as amount_funded_minor,
    count(distinct c.contributor_scope)   as backer_count
  from public.contributions c
  where c.status = 'paid'
  group by c.item_id
) f on f.item_id = i.id
left join (
  select
    c.item_id,
    sum(c.qty_scaled)::bigint             as qty_reserved_scaled
  from public.contributions c
  where c.status = 'pending'
    and (c.provider_session_id is not null or c.quote_expires_at > now())
  group by c.item_id
) r on r.item_id = i.id;

comment on view chipin.v_item_progress is
  'Single source of truth for funding progress. Contains no personal data.';
comment on column chipin.v_item_progress.qty_remaining_scaled is
  'Target minus funded. Ignores reservations: this is the bar.';
comment on column chipin.v_item_progress.qty_available_scaled is
  'What a new backer can actually take: target minus funded minus reservations.';

create or replace view public.v_item_progress
with (security_invoker = false) as
select *
from chipin.v_item_progress
where project_status <> 'draft';

-- If this view ever returns a row, the reservation invariant was bypassed
-- (a manual insert, or allow_overflow turned off after the fact). It is a
-- signal, not a repair: nothing here should be silently corrected.
create or replace view chipin.v_overfunded_items
with (security_invoker = false) as
select
  i.id                    as item_id,
  i.project_id,
  i.title,
  i.qty_target_scaled,
  coalesce(sum(c.qty_scaled), 0)::bigint                          as qty_funded_scaled,
  coalesce(sum(c.qty_scaled), 0)::bigint - i.qty_target_scaled    as qty_over_scaled
from public.resource_items i
join public.projects p on p.id = i.project_id
join public.contributions c on c.item_id = i.id and c.status = 'paid'
where p.allow_overflow = false
group by i.id, i.project_id, i.title, i.qty_target_scaled
having coalesce(sum(c.qty_scaled), 0) > i.qty_target_scaled;

comment on view chipin.v_overfunded_items is
  'Items funded past their target despite allow_overflow = false. Should always be empty.';

-- ============================================================================
-- Privileges
-- ============================================================================
revoke all on function chipin.div_ceil(bigint, bigint) from public;
revoke all on function chipin.gross_up_minor(bigint) from public;
revoke all on function chipin.fee_cover_minor(bigint) from public;
revoke all on function chipin.min_checkout_minor() from public;
revoke all on function chipin.qty_reserved(uuid) from public;
revoke all on function chipin.post_ledger_split(
  public.chipin_ledger_txn_kind, uuid, uuid, text, text, jsonb) from public;

-- start_contribution was dropped above, so its grants went with it.
grant execute on function public.start_contribution(
  uuid, bigint, text, text, boolean, text, boolean) to anon, authenticated;

revoke all on function public.checkout_terms() from public;
grant execute on function public.checkout_terms() to anon, authenticated, service_role;

revoke all on table chipin.settings from public, anon, authenticated;
