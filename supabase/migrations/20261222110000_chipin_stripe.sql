-- ============================================================================
-- chipin.build :: 0009 :: Stripe plumbing
-- ----------------------------------------------------------------------------
-- What Stripe needs from the schema, and nothing more:
--
--   * a place to remember which Checkout Session belongs to which contribution,
--     so a session can be reused instead of recreated, and so a refund can be
--     traced back to a row;
--   * a session id and a payment intent id that can never be reused across
--     contributions (unique, partial);
--   * one RPC for the checkout function to attach the session;
--   * one RPC for the webhook to find the contribution from whatever id Stripe
--     happens to be holding;
--   * a dedicated way to expire a contribution whose checkout lapsed.
--
-- Note the expiry rule change. A contribution now lives in one of two windows:
-- before a Checkout Session exists it is governed by quote_expires_at, and after
-- one exists it is governed by Stripe's own session expiry. Auto-expiring a
-- contribution that has a live checkout would take money and refuse to credit
-- it, so claim_expired_quotes() no longer touches those rows.
-- ============================================================================

alter table public.contributions
  add column if not exists provider_session_id text;

comment on column public.contributions.provider_session_id is
  'Provider checkout session id. Set once, never reused. Governs expiry instead of quote_expires_at.';

-- One session can only ever belong to one contribution.
create unique index if not exists contributions_provider_session_unique
  on public.contributions (provider, provider_session_id)
  where provider_session_id is not null;

-- One captured payment can only ever belong to one contribution. This is what
-- stops a refund from being applied to the wrong row.
create unique index if not exists contributions_provider_ref_unique
  on public.contributions (provider, provider_ref)
  where provider_ref is not null;

-- ---------------------------------------------------------------------------
-- Freeze the session id once attached, on top of the existing immutability
-- rules. Replacing it would orphan a live checkout.
-- ---------------------------------------------------------------------------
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

  if old.provider_session_id is not null
     and new.provider_session_id is distinct from old.provider_session_id then
    raise exception 'checkout session id is set once (contribution %)', old.id
      using errcode = '23514';
  end if;

  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Expiry now respects live checkouts.
-- ---------------------------------------------------------------------------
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
      and provider_session_id is null   -- a live checkout owns its own expiry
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

-- ============================================================================
-- RPC: attach_provider_session
-- ----------------------------------------------------------------------------
-- Called by the checkout function immediately after Stripe returns a session.
-- Idempotent on the session id: a retried request re-attaches the same value
-- and gets the same row back.
-- ============================================================================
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
        provider_session_id = p_session_id
    where id = v_c.id
    returning * into v_c;

  return v_c;
end;
$$;

-- ============================================================================
-- RPC: lookup_contribution
-- ----------------------------------------------------------------------------
-- Stripe hands back a session id, a payment intent id, or nothing but metadata.
-- One lookup that covers all of it, so the webhook has no branching on ids.
-- ============================================================================
create or replace function public.lookup_contribution(
  p_provider text,
  p_session_id text default null,
  p_payment_ref text default null
)
returns public.contributions
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_c public.contributions;
begin
  perform chipin.require_service_role();

  if p_session_id is null and p_payment_ref is null then
    raise exception 'a session id or a payment reference is required' using errcode = '22023';
  end if;

  select * into v_c
  from public.contributions
  where provider = p_provider
    and (
      (p_session_id  is not null and provider_session_id = p_session_id)
      or (p_payment_ref is not null and provider_ref = p_payment_ref)
    )
  order by created_at desc
  limit 1;

  return v_c;   -- null when nothing matches; the caller decides what that means
end;
$$;

-- ============================================================================
-- RPC: expire_contribution
-- ----------------------------------------------------------------------------
-- For checkout.session.expired. Distinct from a failure: nobody declined, the
-- window simply closed. Recorded as a payment event so the trail is complete.
-- ============================================================================
create or replace function public.expire_contribution(
  p_provider text,
  p_provider_event_id text,
  p_contribution_id uuid,
  p_reason text default 'checkout_expired'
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
    jsonb_build_object('expired', true, 'reason', p_reason)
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
    set status = 'expired', failure_code = p_reason
    where id = v_c.id
    returning * into v_c;

  update chipin.payment_events
    set processed_at = now(), outcome = 'applied'
    where id = v_event_id;

  perform chipin.emit_event(
    'contribution.expired', 'contribution', v_c.id,
    jsonb_build_object('reason', p_reason)
  );

  return query select v_c.id, v_c.status::text, true, null::text;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges: service role only, same as the rest of the money surface.
-- ---------------------------------------------------------------------------
do $$
declare
  fn text;
begin
  foreach fn in array array[
    'public.attach_provider_session(uuid, text, text)',
    'public.lookup_contribution(text, text, text)',
    'public.expire_contribution(text, text, uuid, text)'
  ]
  loop
    execute format('revoke all on function %s from public, anon, authenticated', fn);
    execute format('grant execute on function %s to service_role', fn);
  end loop;
end $$;
