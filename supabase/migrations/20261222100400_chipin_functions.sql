-- ============================================================================
-- chipin.build :: 0005 :: the deterministic core
-- ----------------------------------------------------------------------------
-- Ground rules encoded here:
--
--  1. The client never sends an amount. It sends a quantity; the server quotes
--     the price. There is no code path where a browser can decide what a GPU
--     hour costs.
--  2. Every write that moves money or state goes through one of these
--     functions, each of which is SECURITY DEFINER with a pinned search_path.
--     API roles get EXECUTE on the RPCs and nothing else.
--  3. Contributions are quoted, then captured. A capture is idempotent on
--     (provider, provider_event_id) and on contribution state, so a webhook
--     replay is a no-op rather than a double credit.
--  4. State transitions are enforced by trigger, not by convention.
--  5. Funding terms (price, scale, target) freeze the moment an item has a
--     paid contribution. Progress can never retroactively change.
-- ============================================================================

-- ------------------------------------------------------------- guardrails ---
create or replace function chipin.is_service_role()
returns boolean
language sql
stable
set search_path = ''
as $$
  select coalesce(auth.role(), '') = 'service_role';
$$;

create or replace function chipin.require_service_role()
returns void
language plpgsql
stable
set search_path = ''
as $$
begin
  if not chipin.is_service_role() then
    raise exception 'this operation requires the service role' using errcode = '42501';
  end if;
end;
$$;

-- ------------------------------------------------------------ read helpers --
create or replace function chipin.qty_funded(p_item_id uuid)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(c.qty_scaled), 0)
  from public.contributions c
  where c.item_id = p_item_id
    and c.status = 'paid';
$$;

create or replace function chipin.amount_funded(p_item_id uuid)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(c.amount_minor), 0)
  from public.contributions c
  where c.item_id = p_item_id
    and c.status = 'paid';
$$;

-- ------------------------------------------------------------- event outbox --
create or replace function chipin.emit_event(
  p_type text,
  p_aggregate_type text,
  p_aggregate_id uuid,
  p_payload jsonb default '{}'::jsonb
)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into chipin.domain_events (type, aggregate_type, aggregate_id, payload)
  values (p_type, p_aggregate_type, p_aggregate_id, p_payload);
$$;

-- ------------------------------------------------------------------ ledger ---
create or replace function chipin.post_ledger(
  p_kind public.chipin_ledger_txn_kind,
  p_contribution_id uuid,
  p_project_id uuid,
  p_currency text,
  p_memo text,
  p_debit_account text,
  p_credit_account text,
  p_amount_minor bigint
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_txn uuid;
begin
  if p_amount_minor is null or p_amount_minor <= 0 then
    raise exception 'ledger amount must be positive' using errcode = '22023';
  end if;
  if p_debit_account = p_credit_account then
    raise exception 'debit and credit accounts must differ' using errcode = '22023';
  end if;

  insert into chipin.ledger_transactions (kind, contribution_id, project_id, currency, memo)
  values (p_kind, p_contribution_id, p_project_id, p_currency, p_memo)
  returning id into v_txn;

  insert into chipin.ledger_entries (transaction_id, account_code, direction, amount_minor, currency)
  values
    (v_txn, p_debit_account,  'debit',  p_amount_minor, p_currency),
    (v_txn, p_credit_account, 'credit', p_amount_minor, p_currency);

  return v_txn;
end;
$$;

-- ------------------------------------------------------------- updated_at ---
create or replace function public.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists profiles_set_updated_at on public.profiles;
create trigger profiles_set_updated_at
  before update on public.profiles
  for each row execute function public.set_updated_at();

drop trigger if exists projects_set_updated_at on public.projects;
create trigger projects_set_updated_at
  before update on public.projects
  for each row execute function public.set_updated_at();

drop trigger if exists resource_items_set_updated_at on public.resource_items;
create trigger resource_items_set_updated_at
  before update on public.resource_items
  for each row execute function public.set_updated_at();

-- ------------------------------------------------- state machine: money rows --
create or replace function chipin.enforce_contribution_transition()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status = old.status then
    return new;
  end if;

  if not (
       (old.status = 'pending'  and new.status in ('paid', 'failed', 'expired'))
    or (old.status = 'paid'     and new.status = 'refunded')
  ) then
    raise exception 'illegal contribution transition: % -> %', old.status, new.status
      using errcode = '23514';
  end if;

  return new;
end;
$$;

drop trigger if exists contributions_transition_guard on public.contributions;
create trigger contributions_transition_guard
  before update on public.contributions
  for each row execute function chipin.enforce_contribution_transition();

-- The quoted economics of a contribution are frozen forever. Only lifecycle
-- columns may move.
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
  if new.item_id         is distinct from old.item_id
  or new.project_id      is distinct from old.project_id
  or new.qty_scaled      is distinct from old.qty_scaled
  or new.amount_minor    is distinct from old.amount_minor
  or new.currency        is distinct from old.currency
  or new.idempotency_key is distinct from old.idempotency_key
  or new.created_at      is distinct from old.created_at
  or (new.contributor_id    is not null and new.contributor_id    is distinct from old.contributor_id)
  or (new.contributor_email is not null and new.contributor_email is distinct from old.contributor_email) then
    raise exception 'quoted contribution economics are immutable (id %)', old.id
      using errcode = '23514';
  end if;
  return new;
end;
$$;

drop trigger if exists contributions_immutable_guard on public.contributions;
create trigger contributions_immutable_guard
  before update on public.contributions
  for each row execute function chipin.guard_contribution_immutable();

-- An item's unit rate is its contract with backers. Once anyone has paid, the
-- rate and the target are frozen; editing them would rewrite history.
create or replace function chipin.guard_item_funding_terms()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.unit_price_minor  is distinct from old.unit_price_minor
  or new.unit_scale        is distinct from old.unit_scale
  or new.qty_target_scaled is distinct from old.qty_target_scaled then

    if exists (
      select 1 from public.contributions
      where item_id = old.id and status = 'paid'
    ) then
      raise exception 'funding terms are frozen once an item has paid contributions (item %)', old.id
        using errcode = '23514';
    end if;

    if new.qty_target_scaled < chipin.qty_funded(old.id) then
      raise exception 'target cannot be lowered below the quantity already funded'
        using errcode = '23514';
    end if;
  end if;

  -- 'funded' is a system verdict, not an owner opinion.
  if new.status = 'funded' and old.status <> 'funded' then
    if chipin.qty_funded(old.id) < new.qty_target_scaled then
      raise exception 'item cannot be marked funded before its target is met'
        using errcode = '23514';
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists resource_items_terms_guard on public.resource_items;
create trigger resource_items_terms_guard
  before update on public.resource_items
  for each row execute function chipin.guard_item_funding_terms();

-- ============================================================================
-- RPC: create_profile
-- ============================================================================
create or replace function public.create_profile(
  p_handle text,
  p_display_name text
)
returns public.profiles
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_row public.profiles;
begin
  if v_uid is null then
    raise exception 'authentication required' using errcode = '42501';
  end if;

  insert into public.profiles (id, handle, display_name)
  values (v_uid, lower(btrim(p_handle)), btrim(p_display_name))
  on conflict (id) do update
    set display_name = excluded.display_name
  returning * into v_row;

  return v_row;
exception
  when unique_violation then
    raise exception 'handle is already taken' using errcode = '23505';
end;
$$;

-- ============================================================================
-- RPC: quote_contribution  (quantity -> price)
-- ============================================================================
create or replace function public.quote_contribution(
  p_item_id uuid,
  p_qty_scaled bigint
)
returns table (
  item_id uuid,
  project_id uuid,
  qty_scaled bigint,
  amount_minor bigint,
  currency text,
  unit_label text,
  unit_price_minor bigint,
  unit_scale integer,
  qty_remaining_scaled bigint,
  quote_expires_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_item record;
  v_funded bigint;
  v_remaining bigint;
  v_amount bigint;
begin
  if p_qty_scaled is null or p_qty_scaled <= 0 then
    raise exception 'qty_scaled must be a positive integer' using errcode = '22023';
  end if;

  select i.*,
         p.status         as project_status,
         p.currency       as project_currency,
         p.owner_id       as project_owner_id,
         p.allow_overflow as project_allow_overflow
    into v_item
  from public.resource_items i
  join public.projects p on p.id = i.project_id
  where i.id = p_item_id;

  if v_item.id is null then
    raise exception 'resource item not found' using errcode = 'P0002';
  end if;

  if v_item.project_status = 'draft'
     and (auth.uid() is null or auth.uid() <> v_item.project_owner_id) then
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

  v_funded := chipin.qty_funded(p_item_id);
  v_remaining := greatest(0, v_item.qty_target_scaled - v_funded);

  if p_qty_scaled > v_remaining and not v_item.project_allow_overflow then
    raise exception 'only % of % remaining on this item', v_remaining, v_item.qty_target_scaled
      using errcode = '22023';
  end if;

  -- Floor of one minor unit: no contribution is ever free, and no fraction of
  -- a unit can round to zero and quietly buy compute for nothing.
  v_amount := greatest(1, chipin.quote_minor(v_item.unit_price_minor, p_qty_scaled, v_item.unit_scale));

  return query select
    p_item_id,
    v_item.project_id,
    p_qty_scaled,
    v_amount,
    v_item.project_currency,
    v_item.unit_label,
    v_item.unit_price_minor,
    v_item.unit_scale,
    v_remaining,
    now() + interval '30 minutes';
end;
$$;

-- ============================================================================
-- RPC: quote_contribution_for_amount  (price -> quantity, "fund $5 worth")
-- ============================================================================
create or replace function public.quote_contribution_for_amount(
  p_item_id uuid,
  p_amount_minor bigint
)
returns table (
  item_id uuid,
  project_id uuid,
  qty_scaled bigint,
  amount_minor bigint,
  currency text,
  unit_label text,
  unit_price_minor bigint,
  unit_scale integer,
  qty_remaining_scaled bigint,
  quote_expires_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_item record;
  v_funded bigint;
  v_remaining bigint;
  v_qty bigint;
  v_amount bigint;
  v_min_amount bigint;
begin
  if p_amount_minor is null or p_amount_minor <= 0 then
    raise exception 'amount_minor must be a positive integer' using errcode = '22023';
  end if;

  select i.*,
         p.status         as project_status,
         p.currency       as project_currency,
         p.owner_id       as project_owner_id,
         p.allow_overflow as project_allow_overflow
    into v_item
  from public.resource_items i
  join public.projects p on p.id = i.project_id
  where i.id = p_item_id;

  if v_item.id is null then
    raise exception 'resource item not found' using errcode = 'P0002';
  end if;

  if v_item.project_status = 'draft'
     and (auth.uid() is null or auth.uid() <> v_item.project_owner_id) then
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

  v_funded := chipin.qty_funded(p_item_id);
  v_remaining := greatest(0, v_item.qty_target_scaled - v_funded);

  -- Floor: a backer never gets more compute than they paid for.
  v_qty := chipin.units_for_minor(v_item.unit_price_minor, p_amount_minor, v_item.unit_scale);

  if v_qty is null or v_qty <= 0 then
    v_min_amount := greatest(1, chipin.quote_minor(v_item.unit_price_minor, 1, v_item.unit_scale));
    raise exception 'amount is below the smallest fundable step (% minor units)', v_min_amount
      using errcode = '22023';
  end if;

  if v_qty > v_remaining and not v_item.project_allow_overflow then
    v_qty := v_remaining;
  end if;

  if v_qty <= 0 then
    raise exception 'item is fully funded' using errcode = '22023';
  end if;

  v_amount := greatest(1, chipin.quote_minor(v_item.unit_price_minor, v_qty, v_item.unit_scale));

  return query select
    p_item_id,
    v_item.project_id,
    v_qty,
    v_amount,
    v_item.project_currency,
    v_item.unit_label,
    v_item.unit_price_minor,
    v_item.unit_scale,
    v_remaining,
    now() + interval '30 minutes';
end;
$$;

-- ============================================================================
-- RPC: start_contribution
-- ----------------------------------------------------------------------------
-- Creates the pending row. The amount is derived here, never supplied.
-- Idempotent on (contributor scope, idempotency key): a double-tap on the
-- "chip in" button returns the first row instead of creating a second charge.
-- ============================================================================
create or replace function public.start_contribution(
  p_item_id uuid,
  p_qty_scaled bigint,
  p_idempotency_key text,
  p_message text default null,
  p_is_anonymous boolean default false,
  p_contributor_email text default null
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
  v_funded bigint;
  v_remaining bigint;
  v_amount bigint;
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

  -- Serialize on the item row so two simultaneous backers cannot both take
  -- the last remaining units.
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

  v_funded := chipin.qty_funded(p_item_id);
  v_remaining := greatest(0, v_item.qty_target_scaled - v_funded);

  if p_qty_scaled > v_remaining and not v_item.project_allow_overflow then
    raise exception 'only % of % remaining on this item', v_remaining, v_item.qty_target_scaled
      using errcode = '22023';
  end if;

  v_amount := greatest(1, chipin.quote_minor(v_item.unit_price_minor, p_qty_scaled, v_item.unit_scale));

  insert into public.contributions (
    project_id, item_id, contributor_id, contributor_email, is_anonymous,
    qty_scaled, amount_minor, currency, status, idempotency_key,
    quote_expires_at, message
  ) values (
    v_item.project_id, p_item_id, v_uid, v_email, coalesce(p_is_anonymous, false),
    p_qty_scaled, v_amount, v_item.project_currency, 'pending', p_idempotency_key,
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
      'currency', v_row.currency
    )
  );

  return v_row;
end;
$$;

-- ============================================================================
-- RPC: apply_payment_event
-- ----------------------------------------------------------------------------
-- The only way money becomes progress. Called by the payment webhook handler
-- with the service role. Idempotent twice over:
--   * unique (provider, provider_event_id)  -> the event row cannot exist twice
--   * contribution status guard             -> 'paid' is terminal
-- A mismatched capture amount is refused rather than partially credited.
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

  -- Exact capture only. Under- or over-payment is a reconciliation job, not
  -- a partial credit.
  if p_amount_minor is not null and p_amount_minor <> v_c.amount_minor then
    update public.contributions
      set status = 'failed', failure_code = 'amount_mismatch'
      where id = v_c.id;

    update chipin.payment_events
      set processed_at = now(), outcome = 'rejected', reason = 'amount_mismatch'
      where id = v_event_id;

    perform chipin.emit_event(
      'contribution.failed', 'contribution', v_c.id,
      jsonb_build_object('reason', 'amount_mismatch',
                         'expected_minor', v_c.amount_minor,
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

  perform chipin.post_ledger(
    'contribution'::public.chipin_ledger_txn_kind,
    v_c.id,
    v_c.project_id,
    v_c.currency,
    'contribution captured',
    'platform:clearing',
    'project:' || v_c.project_id::text || ':available',
    v_c.amount_minor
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
-- RPC: record_payment_failure
-- ============================================================================
create or replace function public.record_payment_failure(
  p_provider text,
  p_provider_event_id text,
  p_contribution_id uuid,
  p_failure_code text default 'provider_declined',
  p_payload jsonb default '{}'::jsonb
)
returns table (
  contribution_id uuid,
  contribution_status text,
  applied boolean,
  reason text
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_event_id uuid;
  v_c public.contributions;
begin
  perform chipin.require_service_role();

  insert into chipin.payment_events (
    provider, provider_event_id, contribution_id, kind, payload
  ) values (
    p_provider, p_provider_event_id, p_contribution_id, 'payment_failed',
    coalesce(p_payload, '{}'::jsonb)
  )
  on conflict (provider, provider_event_id) do nothing
  returning id into v_event_id;

  if v_event_id is null then
    return query select p_contribution_id,
                        (select c.status::text from public.contributions c where c.id = p_contribution_id),
                        false, 'duplicate_event'::text;
    return;
  end if;

  select * into v_c from public.contributions where id = p_contribution_id for update;

  if v_c.id is null then
    update chipin.payment_events
      set processed_at = now(), outcome = 'rejected', reason = 'contribution_not_found'
      where id = v_event_id;
    return query select p_contribution_id, null::text, false, 'contribution_not_found'::text;
    return;
  end if;

  if v_c.status <> 'pending' then
    update chipin.payment_events
      set processed_at = now(), outcome = 'ignored', reason = 'contribution_' || v_c.status::text
      where id = v_event_id;
    return query select v_c.id, v_c.status::text, false,
                        ('contribution_' || v_c.status::text)::text;
    return;
  end if;

  update public.contributions
    set status = 'failed', failure_code = coalesce(p_failure_code, 'provider_declined')
    where id = v_c.id
    returning * into v_c;

  update chipin.payment_events
    set processed_at = now(), outcome = 'applied'
    where id = v_event_id;

  perform chipin.emit_event(
    'contribution.failed', 'contribution', v_c.id,
    jsonb_build_object('reason', coalesce(p_failure_code, 'provider_declined'))
  );

  return query select v_c.id, v_c.status::text, true, null::text;
end;
$$;

-- ============================================================================
-- RPC: refund_contribution
-- ----------------------------------------------------------------------------
-- Reverses the ledger, drops progress, and reopens the item if the refund
-- pushed it back under target.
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

  perform chipin.post_ledger(
    'refund'::public.chipin_ledger_txn_kind,
    v_c.id,
    v_c.project_id,
    v_c.currency,
    coalesce(p_reason, 'refund'),
    'project:' || v_c.project_id::text || ':available',
    'platform:clearing',
    v_c.amount_minor
  );

  perform chipin.emit_event(
    'contribution.refunded', 'contribution', v_c.id,
    jsonb_build_object(
      'item_id', v_c.item_id,
      'amount_minor', v_c.amount_minor,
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
-- RPC: claim_expired_quotes
-- ----------------------------------------------------------------------------
-- Housekeeping, safe to run from cron every minute. SKIP LOCKED so parallel
-- runs never fight.
-- ============================================================================
create or replace function public.claim_expired_quotes(p_limit integer default 500)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_count integer;
begin
  perform chipin.require_service_role();

  with expired as (
    select id
    from public.contributions
    where status = 'pending'
      and quote_expires_at < now()
    order by quote_expires_at
    limit greatest(1, coalesce(p_limit, 500))
    for update skip locked
  )
  update public.contributions c
    set status = 'expired'
    from expired e
    where c.id = e.id;

  get diagnostics v_count = row_count;
  return v_count;
end;
$$;
