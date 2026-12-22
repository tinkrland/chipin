-- ============================================================================
-- chipin.build :: 0011 :: abuse limits on quote creation
-- ----------------------------------------------------------------------------
-- Reservations are only safe if quoting is not free. Since 0010, a pending
-- contribution holds its units, which means an unauthenticated attacker can
-- quote every remaining unit on an item and never pay, freezing the item for
-- as long as the checkout lives (24h at Stripe's maximum). Repeating that on a
-- loop is free denial of funding.
--
-- Two limits, both enforced in the database because the edge function is not
-- the only possible caller:
--
--   1. open quotes per contributor per item   -> stops stacking holds
--   2. quotes per contributor per hour        -> stops hammering
--
-- What this does NOT fix, stated plainly: one attacker with one identity and
-- one live checkout can still hold an item until Stripe expires the session.
-- Per-identity limits cannot see that, and a cap on how much one backer may
-- hold would break the product, because covering the whole tab is a feature.
-- The real fix is for cron to *expire the Stripe session* when the quote
-- window lapses, which needs the outbox worker. Recorded in the README as a
-- known gap with its fix identified rather than papered over here.
--
-- Also stated plainly: guest scopes are emails, so a guest can rotate them.
-- Identity limits are advisory for guests. Per-IP limits belong at the edge,
-- where the IP is actually visible, and are not attempted here.
-- ============================================================================

-- ============================================================================
-- Settings
-- ============================================================================
alter table chipin.settings
  add column if not exists max_open_quotes_per_item integer not null default 2;
alter table chipin.settings
  add column if not exists max_quotes_per_hour integer not null default 60;

do $$ begin
  alter table chipin.settings
    add constraint settings_open_quotes_valid check (max_open_quotes_per_item > 0);
exception when duplicate_object then null; end $$;

do $$ begin
  alter table chipin.settings
    add constraint settings_hourly_valid check (max_quotes_per_hour > 0);
exception when duplicate_object then null; end $$;

comment on column chipin.settings.max_open_quotes_per_item is
  'Unpaid quotes one identity may hold on a single item at once.';
comment on column chipin.settings.max_quotes_per_hour is
  'Quote attempts one identity may make per hour.';

-- ============================================================================
-- Fixed-window counters
-- ----------------------------------------------------------------------------
-- A fixed window is used rather than a sliding one on purpose: it is one row
-- per (scope, action, window), so the counter is a single atomic upsert instead
-- of a scan, and it cannot be raced. The cost is that a caller can burst at a
-- window boundary, which for a 60/hour quote limit is not worth the extra
-- machinery.
-- ============================================================================
create table if not exists chipin.rate_limits (
  scope         text not null,
  action        text not null,
  window_start  timestamptz not null,
  used          integer not null default 0,
  updated_at    timestamptz not null default now(),

  primary key (scope, action, window_start),
  constraint rate_limits_used_valid check (used >= 0),
  constraint rate_limits_scope_len check (char_length(scope) between 1 and 320),
  constraint rate_limits_action_len check (char_length(action) between 1 and 64)
);

comment on table chipin.rate_limits is
  'Fixed-window abuse counters. Not exposed through the API.';

-- ---------------------------------------------------------------------------
-- Consume one unit. Returns the new count (1..p_max), or 0 when the caller is
-- over the limit. A returned 0 is the only denial signal and can never be a
-- legitimate count.
--
-- The conditional UPDATE is what makes this race-free: two concurrent callers
-- at p_max - 1 cannot both succeed, because the second one's WHERE clause is
-- re-evaluated against the row the first one just committed.
-- ---------------------------------------------------------------------------
create or replace function chipin.consume_rate_limit(
  p_scope text,
  p_action text,
  p_max integer,
  p_window_seconds integer
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_bucket timestamptz;
  v_used   integer;
begin
  if p_scope is null or btrim(p_scope) = '' then
    raise exception 'rate limit scope is required' using errcode = '22023';
  end if;
  if p_max is null or p_max <= 0 then
    raise exception 'rate limit max must be positive' using errcode = '22023';
  end if;
  if p_window_seconds is null or p_window_seconds <= 0 then
    raise exception 'rate limit window must be positive' using errcode = '22023';
  end if;

  v_bucket := to_timestamp(
    floor(extract(epoch from now()) / p_window_seconds) * p_window_seconds
  );

  insert into chipin.rate_limits as r (scope, action, window_start, used, updated_at)
  values (p_scope, p_action, v_bucket, 1, now())
  on conflict (scope, action, window_start) do update
    set used = r.used + 1,
        updated_at = now()
    where r.used < p_max
  returning r.used into v_used;

  return coalesce(v_used, 0);
end;
$$;

comment on function chipin.consume_rate_limit(text, text, integer, integer) is
  'Atomically consumes one unit of a fixed-window allowance. 0 means denied.';

-- ---------------------------------------------------------------------------
-- Housekeeping. Any anon caller can write to this table through the RPCs, so
-- it needs a floor under its growth. Wire to the same cron as
-- claim_expired_quotes().
-- ---------------------------------------------------------------------------
create or replace function public.prune_rate_limits(p_keep interval default '1 day')
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_deleted integer;
begin
  perform chipin.require_service_role();

  if p_keep is null or p_keep < interval '1 hour' then
    raise exception 'keep window must be at least one hour' using errcode = '22023';
  end if;

  delete from chipin.rate_limits where window_start < now() - p_keep;
  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$$;

comment on function public.prune_rate_limits(interval) is
  'Drops expired rate-limit buckets. Safe to run from cron.';

-- Supports the open-quote count without scanning paid history.
create index if not exists contributions_open_quote_idx
  on public.contributions (item_id, contributor_scope)
  where status = 'pending';

-- ============================================================================
-- RPC: start_contribution (v3)
-- ----------------------------------------------------------------------------
-- Same signature as v2, so grants survive the replace. Adds the two limits
-- immediately before the insert, so only attempts that passed every other
-- validation are counted against the allowance.
-- ============================================================================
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
  v_open_quotes integer;
  v_used integer;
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

  -- Idempotent replay: same key, same contributor, same row. Checked before
  -- any limit, so a retry of a request that already succeeded is never
  -- penalised for being retried.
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

  -- ------------------------------------------------ abuse limits, last
  -- Placed after every other check so a caller is only charged for attempts
  -- that were otherwise valid.

  select count(*) into v_open_quotes
  from public.contributions c
  where c.item_id = p_item_id
    and c.contributor_scope = v_scope
    and c.status = 'pending';

  if v_open_quotes >= v_settings.max_open_quotes_per_item then
    raise exception 'too many open checkouts on this item (% of %); finish or abandon one first',
      v_open_quotes, v_settings.max_open_quotes_per_item
      using errcode = '53400';
  end if;

  v_used := chipin.consume_rate_limit(
    v_scope, 'start_contribution', v_settings.max_quotes_per_hour, 3600
  );

  if v_used = 0 then
    raise exception 'too many contribution attempts this hour (limit %); try again later',
      v_settings.max_quotes_per_hour
      using errcode = '53400';
  end if;

  -- ---------------------------------------------------------------- quote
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
-- Privileges
-- ============================================================================
revoke all on function chipin.consume_rate_limit(text, text, integer, integer) from public;
revoke all on table chipin.rate_limits from public, anon, authenticated;

revoke all on function public.prune_rate_limits(interval) from public;
grant execute on function public.prune_rate_limits(interval) to service_role;
