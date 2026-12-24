-- ============================================================================
-- chipin.build :: 0014 :: the outbox
-- ----------------------------------------------------------------------------
-- chipin.domain_events has been written since 0003 and nothing has ever read
-- it. This is the reader.
--
-- Two decisions worth stating up front:
--
--   1. The event log stays append-only. Delivery state lives in a separate
--      table, so "what happened" and "did we manage to tell anyone" never
--      share a row. A redelivery cannot rewrite history.
--
--   2. Payloads carry ids and money, never addresses. The worker resolves the
--      recipient at send time from the aggregate. An immutable log should not
--      become a copy of everyone's email address.
--
-- Delivery is at-least-once by design. A worker that dies between sending and
-- completing gets its delivery retried, so handlers must be idempotent. Exactly
-- -once across a network boundary is a lie; at-least-once plus an idempotent
-- handler is the truth.
-- ============================================================================

do $$ begin
  create type public.chipin_delivery_status as enum ('pending', 'delivered', 'dead');
exception when duplicate_object then null; end $$;

-- ------------------------------------------------------------------ routing --
-- Declarative, so adding a channel is a row and not a migration.
create table if not exists chipin.event_routes (
  event_type text not null,
  channel    text not null check (channel in ('email', 'discord', 'analytics')),
  enabled    boolean not null default true,
  primary key (event_type, channel)
);

comment on table chipin.event_routes is
  'Which channels each domain event fans out to. A channel is claimed only if the worker is configured for it.';

insert into chipin.event_routes (event_type, channel, enabled) values
  -- the backer needs a receipt, the builder needs to know they got paid
  ('contribution.paid',     'email',     true),
  ('contribution.paid',     'analytics', true),
  ('contribution.failed',   'email',     true),
  ('contribution.refunded', 'email',     true),
  -- the moment the whole product exists for
  ('item.funded',           'email',     true),
  ('item.funded',           'discord',   true),
  ('item.funded',           'analytics', true),
  -- funnel signal, not something anyone wants an email about
  ('contribution.pending',  'analytics', true),
  ('contribution.expired',  'analytics', true),
  ('item.reopened',         'analytics', true)
on conflict (event_type, channel) do nothing;

-- --------------------------------------------------------------- deliveries --
create table if not exists chipin.outbox_deliveries (
  id              uuid primary key default gen_random_uuid(),
  event_id        bigint not null references chipin.domain_events(id) on delete cascade,
  channel         text not null,
  status          public.chipin_delivery_status not null default 'pending',
  attempts        integer not null default 0 check (attempts >= 0),
  last_error      text,
  next_attempt_at timestamptz not null default now(),
  locked_until    timestamptz,
  locked_by       text,
  delivered_at    timestamptz,
  created_at      timestamptz not null default now(),
  unique (event_id, channel),
  constraint outbox_delivered_at_consistency
    check ((status = 'delivered') = (delivered_at is not null))
);

comment on table chipin.outbox_deliveries is
  'One row per (event, channel). Mutable delivery state; the event itself stays immutable.';
comment on column chipin.outbox_deliveries.locked_by is
  'Worker holding the claim. Only the holder may complete or fail the row.';

create index if not exists outbox_ready_idx
  on chipin.outbox_deliveries (next_attempt_at, created_at)
  where status = 'pending';

create index if not exists outbox_event_idx
  on chipin.outbox_deliveries (event_id);

create index if not exists outbox_dead_idx
  on chipin.outbox_deliveries (channel, status)
  where status = 'dead';

-- ---------------------------------------------------------------- backfill ---
-- Events emitted before this migration have no delivery rows. Queue them once
-- so nothing that happened during the build is silently forgotten.
insert into chipin.outbox_deliveries (event_id, channel)
select e.id, r.channel
from chipin.domain_events e
join chipin.event_routes r on r.event_type = e.type and r.enabled
where not exists (
  select 1 from chipin.outbox_deliveries d
  where d.event_id = e.id and d.channel = r.channel
);

-- ------------------------------------------------------------- fan out ------
-- Same signature as before, so every existing emit_event call site is
-- unchanged. It now also queues a delivery per routed channel.
create or replace function chipin.emit_event(
  p_type text,
  p_aggregate_type text,
  p_aggregate_id uuid,
  p_payload jsonb default '{}'::jsonb
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_event_id bigint;
begin
  insert into chipin.domain_events (type, aggregate_type, aggregate_id, payload)
  values (p_type, p_aggregate_type, p_aggregate_id, coalesce(p_payload, '{}'::jsonb))
  returning id into v_event_id;

  insert into chipin.outbox_deliveries (event_id, channel)
  select v_event_id, r.channel
  from chipin.event_routes r
  where r.event_type = p_type
    and r.enabled
  on conflict (event_id, channel) do nothing;
end;
$$;

-- Deterministic retry ladder: 30s, 60s, 2m, 4m, 8m, 16m, 32m, then hourly.
create or replace function chipin.backoff_seconds(p_attempts integer)
returns integer
language sql
immutable
set search_path = ''
as $$
  select least(3600, 15 * (2 ^ least(greatest(p_attempts, 1), 8)))::integer;
$$;

-- ------------------------------------------------------------------ claim ----
create or replace function public.claim_outbox(
  p_worker text,
  p_limit integer default 50,
  p_lock_seconds integer default 120,
  p_channels text[] default null
)
returns table (
  delivery_id uuid,
  event_id bigint,
  event_type text,
  aggregate_type text,
  aggregate_id uuid,
  payload jsonb,
  channel text,
  attempts integer
)
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform chipin.require_service_role();

  if p_worker is null or btrim(p_worker) = '' then
    raise exception 'worker id is required' using errcode = '22023';
  end if;
  if p_limit is null or p_limit < 1 or p_limit > 500 then
    raise exception 'limit must be between 1 and 500' using errcode = '22023';
  end if;
  if p_lock_seconds is null or p_lock_seconds < 30 then
    raise exception 'lock_seconds must be at least 30' using errcode = '22023';
  end if;

  return query
  with ready as (
    select d.id
    from chipin.outbox_deliveries d
    where d.status = 'pending'
      and d.next_attempt_at <= now()
      and (d.locked_until is null or d.locked_until <= now())
      and (p_channels is null or d.channel = any (p_channels))
    order by d.next_attempt_at, d.created_at
    limit p_limit
    for update skip locked
  ),
  claimed as (
    update chipin.outbox_deliveries d
       set locked_until = now() + make_interval(secs => p_lock_seconds::double precision),
           locked_by = p_worker,
           attempts = d.attempts + 1
      from ready
     where d.id = ready.id
    returning d.id, d.event_id, d.channel, d.attempts
  )
  select c.id, e.id, e.type, e.aggregate_type, e.aggregate_id, e.payload, c.channel, c.attempts
  from claimed c
  join chipin.domain_events e on e.id = c.event_id;
end;
$$;

-- ----------------------------------------------------------------- complete --
create or replace function public.complete_outbox(
  p_delivery_id uuid,
  p_worker text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_rows integer;
begin
  perform chipin.require_service_role();

  update chipin.outbox_deliveries
     set status = 'delivered',
         delivered_at = now(),
         locked_until = null,
         locked_by = null,
         last_error = null
   where id = p_delivery_id
     and locked_by = p_worker
     and status = 'pending';

  get diagnostics v_rows = row_count;
  return v_rows = 1;
end;
$$;

-- --------------------------------------------------------------------- fail --
-- Returns the state the delivery landed in: 'pending' for a retry, 'dead' once
-- it has burned its attempts.
create or replace function public.fail_outbox(
  p_delivery_id uuid,
  p_worker text,
  p_error text,
  p_max_attempts integer default 8
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_d chipin.outbox_deliveries;
begin
  perform chipin.require_service_role();

  select * into v_d
  from chipin.outbox_deliveries
  where id = p_delivery_id
    and locked_by = p_worker
    and status = 'pending'
  for update;

  if v_d.id is null then
    raise exception 'delivery % is not claimed by %', p_delivery_id, p_worker
      using errcode = '22023';
  end if;

  if v_d.attempts >= greatest(p_max_attempts, 1) then
    update chipin.outbox_deliveries
       set status = 'dead',
           last_error = left(coalesce(p_error, 'unknown'), 500),
           locked_until = null,
           locked_by = null
     where id = v_d.id;
    return 'dead';
  end if;

  update chipin.outbox_deliveries
     set status = 'pending',
         last_error = left(coalesce(p_error, 'unknown'), 500),
         next_attempt_at = now() + make_interval(secs => chipin.backoff_seconds(v_d.attempts)::double precision),
         locked_until = null,
         locked_by = null
   where id = v_d.id;

  return 'pending';
end;
$$;

-- ------------------------------------------------------------------- health --
create or replace view chipin.v_outbox_health
with (security_invoker = false) as
select
  d.channel,
  d.status,
  count(*)::bigint                                  as deliveries,
  coalesce(sum(d.attempts), 0)::bigint              as attempts,
  min(d.created_at)                                 as oldest_created_at,
  min(d.next_attempt_at) filter (where d.status = 'pending') as next_attempt_at
from chipin.outbox_deliveries d
group by d.channel, d.status;

comment on view chipin.v_outbox_health is
  'Ops view: delivery counts per channel and state. A rising dead count means a handler is broken, not that the queue is.';

-- ============================================================================
-- Closing the hold: a live checkout can hold capacity, but not forever.
-- ----------------------------------------------------------------------------
-- 0012 made claim_expired_quotes skip anything with a provider session, so
-- Stripe owns expiry. That is right, but Stripe's ceiling is 24 hours, which
-- means one identity with one unpaid session can freeze an item for a day. The
-- per-identity limits in 0013 cannot see that, and capping how much one backer
-- may hold would break a real feature.
--
-- So the worker expires the session itself once it has been held too long. The
-- row then releases capacity exactly the way an abandoned quote does, through
-- expire_contribution, and no money can arrive afterwards because the session
-- is dead at Stripe.
-- ============================================================================

alter table public.contributions
  add column if not exists session_attached_at timestamptz;

comment on column public.contributions.session_attached_at is
  'When the checkout session was bound. The hold clock runs from here, not from created_at.';

alter table chipin.settings
  add column if not exists max_checkout_hold_minutes integer not null default 120
    check (max_checkout_hold_minutes >= 5);

comment on column chipin.settings.max_checkout_hold_minutes is
  'How long an unpaid checkout may hold capacity before the worker expires the session.';

-- The hold clock is set once, like the session id itself.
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

  if old.session_attached_at is not null
     and new.session_attached_at is distinct from old.session_attached_at then
    raise exception 'checkout hold clock is set once (contribution %)', old.id
      using errcode = '23514';
  end if;

  return new;
end;
$$;

create or replace function public.attach_provider_session(
  p_contribution_id uuid,
  p_provider text,
  p_session_id text
)
returns public.contributions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_c public.contributions;
begin
  perform chipin.require_service_role();

  if p_session_id is null or btrim(p_session_id) = '' then
    raise exception 'session id is required' using errcode = '22023';
  end if;

  select * into v_c from public.contributions where id = p_contribution_id for update;

  if v_c.id is null then
    raise exception 'contribution not found' using errcode = 'P0002';
  end if;

  if v_c.status <> 'pending' then
    raise exception 'contribution is % and cannot take a checkout session', v_c.status
      using errcode = '22023';
  end if;

  if v_c.provider_session_id is not null then
    if v_c.provider_session_id = p_session_id then
      return v_c;   -- already attached, nothing to do
    end if;
    raise exception 'contribution already has a different checkout session'
      using errcode = '23505';
  end if;

  update public.contributions
    set provider = coalesce(v_c.provider, p_provider),
        provider_session_id = p_session_id,
        session_attached_at = now()
    where id = v_c.id
    returning * into v_c;

  return v_c;
end;
$$;

-- What the worker should ask the provider to expire. Oldest hold first.
create or replace function public.quotes_needing_session_expiry(p_limit integer default 50)
returns table (
  contribution_id uuid,
  provider text,
  provider_session_id text,
  held_seconds integer
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hold interval;
begin
  perform chipin.require_service_role();

  select make_interval(mins => s.max_checkout_hold_minutes) into v_hold
  from chipin.settings s where s.id;

  return query
  select c.id,
         c.provider,
         c.provider_session_id,
         extract(epoch from (now() - c.session_attached_at))::integer
  from public.contributions c
  where c.status = 'pending'
    and c.provider_session_id is not null
    and c.session_attached_at is not null
    and c.session_attached_at < now() - v_hold
  order by c.session_attached_at
  limit greatest(p_limit, 1);
end;
$$;

-- ------------------------------------------------------------------ grants ---
revoke all on function public.claim_outbox(text, integer, integer, text[]) from public, anon, authenticated;
revoke all on function public.complete_outbox(uuid, text) from public, anon, authenticated;
revoke all on function public.fail_outbox(uuid, text, text, integer) from public, anon, authenticated;
revoke all on function public.quotes_needing_session_expiry(integer) from public, anon, authenticated;
grant execute on function public.claim_outbox(text, integer, integer, text[]) to service_role;
grant execute on function public.complete_outbox(uuid, text) to service_role;
grant execute on function public.fail_outbox(uuid, text, text, integer) to service_role;
grant execute on function public.quotes_needing_session_expiry(integer) to service_role;

revoke all on function chipin.backoff_seconds(integer) from public, anon, authenticated;
revoke all on function chipin.emit_event(text, text, uuid, jsonb) from public, anon, authenticated;

revoke all on all tables in schema chipin from public, anon, authenticated;
