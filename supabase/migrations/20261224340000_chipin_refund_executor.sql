-- ============================================================================
-- chipin.build :: 0034 :: the refund executor
--
-- 0033 made a refund a debt: it stops at platform:refunds_pending until
-- settle_refund posts it out. nothing paid those debts. this adds the worker
-- side, deliberately the same shape as claim_disbursements so there is one
-- leasing story in the codebase and not two:
--
--   claim_refunds   exclusive lease, attempts cap, expired lease reclaimable
--   the executor    calls stripe, then settles or releases
--   release_refund  hands the row back with the reason it failed
--
-- the lease is not a nicety here. localstripe will happily refund the same
-- payment intent twice and answer 200 both times, so the provider is not the
-- thing that stops a double refund. two workers claiming the same debt is a
-- real double refund, and only the database can prevent it.
-- ============================================================================
\set ON_ERROR_STOP on

-- ----------------------------------------------------------------------------
-- 1. the lease
-- ----------------------------------------------------------------------------
alter table public.contributions
  add column if not exists refund_leased_until timestamptz,
  add column if not exists refund_claimed_by   text,
  add column if not exists refund_attempts     integer not null default 0,
  add column if not exists refund_last_error   text;

alter table public.contributions
  drop constraint if exists contributions_refund_lease_refunded;
alter table public.contributions
  add constraint contributions_refund_lease_refunded
  check (refund_leased_until is null or status = 'refunded');

-- a settled refund cannot still be leased: settling clears the lease in the
-- same statement, and this is what would catch a version that forgot to
alter table public.contributions
  drop constraint if exists contributions_refund_lease_open;
alter table public.contributions
  add constraint contributions_refund_lease_open
  check (refund_leased_until is null or refund_settled_at is null);

alter table public.contributions
  drop constraint if exists contributions_refund_error_len;
alter table public.contributions
  add constraint contributions_refund_error_len
  check (refund_last_error is null or char_length(btrim(refund_last_error)) between 1 and 500);

alter table public.contributions
  drop constraint if exists contributions_refund_attempts_valid;
alter table public.contributions
  add constraint contributions_refund_attempts_valid
  check (refund_attempts >= 0);

comment on column public.contributions.refund_leased_until is
  'a worker holds this refund until then. expired leases are claimable again, which is how a crashed worker''s work comes back without a reaper.';

create index if not exists contributions_refund_queue
  on public.contributions (refunded_at)
  where status = 'refunded' and refund_settled_at is null;

-- ----------------------------------------------------------------------------
-- 2. claiming
-- ----------------------------------------------------------------------------
create or replace function public.claim_refunds(
  p_worker        text,
  p_limit         integer default 20,
  p_lease_seconds integer default 120,
  p_max_attempts  integer default 3
) returns setof public.contributions
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform chipin.require_service_role();

  if p_worker is null or char_length(btrim(p_worker)) < 1 then
    raise exception 'a claim needs a worker name' using errcode = '22023';
  end if;
  if p_limit is null or p_limit < 1 or p_limit > 100 then
    raise exception 'limit must be between 1 and 100' using errcode = '22023';
  end if;
  if p_lease_seconds is null or p_lease_seconds < 30 then
    raise exception 'a lease shorter than 30 seconds is not a lease' using errcode = '22023';
  end if;

  -- a debt with no payment reference cannot be paid by anybody, so it is not
  -- claimable: it waits for a person. the queue view says so rather than
  -- letting a worker burn attempts on it.
  return query
  update public.contributions c
     set refund_leased_until = now() + make_interval(secs => p_lease_seconds),
         refund_claimed_by   = btrim(p_worker),
         refund_attempts     = c.refund_attempts + 1
   where c.id in (
     select q.id
     from public.contributions q
     where q.status = 'refunded'
       and q.refund_settled_at is null
       and q.provider_ref is not null
       and q.refund_attempts < p_max_attempts
       and (q.refund_leased_until is null or q.refund_leased_until < now())
     order by q.refunded_at
     for update skip locked
     limit p_limit
   )
  returning c.*;
end;
$$;

revoke all on function public.claim_refunds(text, integer, integer, integer) from public;
grant execute on function public.claim_refunds(text, integer, integer, integer) to service_role;

comment on function public.claim_refunds(text, integer, integer, integer) is
  'leases refunds that are owed and payable. skip locked, so two workers take different debts instead of refunding the same one twice.';

-- ----------------------------------------------------------------------------
-- 3. handing it back
-- ----------------------------------------------------------------------------
create or replace function public.release_refund(
  p_contribution_id uuid,
  p_reason          text
)
returns public.contributions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_c     public.contributions;
  v_why   text := nullif(btrim(p_reason), '');
begin
  perform chipin.require_service_role();

  if v_why is null then
    raise exception 'a released refund needs the reason it was released' using errcode = '22023';
  end if;

  select * into v_c from public.contributions where id = p_contribution_id for update;

  if v_c.id is null then
    raise exception 'contribution not found' using errcode = 'P0002';
  end if;
  if v_c.status <> 'refunded' then
    raise exception 'only a refunded contribution can be released (current: %)', v_c.status
      using errcode = '22023';
  end if;
  if v_c.refund_settled_at is not null then
    raise exception 'this refund is already settled, so there is nothing to release' using errcode = '22023';
  end if;

  update public.contributions
     set refund_leased_until = null,
         refund_claimed_by   = null,
         refund_last_error   = left(v_why, 500)
   where id = v_c.id
  returning * into v_c;

  return v_c;
end;
$$;

revoke all on function public.release_refund(uuid, text) from public;
grant execute on function public.release_refund(uuid, text) to service_role;

comment on function public.release_refund(uuid, text) is
  'drops the lease and records why, so the debt goes back on the queue with its history rather than disappearing.';

-- ----------------------------------------------------------------------------
-- 4. settling clears the lease
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.settle_refund(p_contribution_id uuid, p_ref text)
 RETURNS contributions
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_c   public.contributions;
  v_ref text := nullif(btrim(p_ref), '');
begin
  perform chipin.require_service_role();

  select * into v_c from public.contributions where id = p_contribution_id for update;

  if v_c.id is null then
    raise exception 'contribution not found' using errcode = 'P0002';
  end if;

  if v_c.status <> 'refunded' then
    raise exception 'only a refunded contribution can be settled (current: %)', v_c.status
      using errcode = '22023';
  end if;

  -- a retry is a retry: the provider webhook can fire twice and the second one
  -- must not move money a second time
  if v_c.refund_settled_at is not null then
    return v_c;
  end if;

  if v_ref is null then
    raise exception 'a settled refund needs the provider reference that paid it'
      using errcode = '22023';
  end if;

  perform chipin.post_ledger(
    'refund_settled'::public.chipin_ledger_txn_kind,
    v_c.id,
    v_c.project_id,
    v_c.currency,
    'refund settled ' || v_ref,
    'platform:refunds_pending',
    'platform:clearing',
    v_c.total_charge_minor
  );

  update public.contributions
     set refund_settled_at = now(), refund_ref = v_ref,
         refund_leased_until = null, refund_claimed_by = null,
         refund_last_error = null
   where id = v_c.id
  returning * into v_c;

  perform chipin.emit_event(
    'contribution.refund_settled', 'contribution', v_c.id,
    jsonb_build_object(
      'item_id', v_c.item_id,
      'amount_minor', v_c.total_charge_minor,
      'currency', v_c.currency,
      'refund_ref', v_ref
    )
  );

  return v_c;
end;
$function$;

-- ----------------------------------------------------------------------------
-- 5. the queue says who can actually pay it
-- ----------------------------------------------------------------------------
drop view if exists public.v_refunds_pending;

create or replace view public.v_refunds_pending
with (security_invoker = false) as
select
  c.id                as contribution_id,
  c.item_id,
  c.project_id,
  c.currency,
  c.total_charge_minor,
  c.refunded_at,
  c.failure_code      as reason,
  c.contributor_id,
  c.contributor_email,
  c.refund_attempts,
  c.refund_claimed_by,
  c.refund_leased_until,
  c.refund_last_error,
  now() - c.refunded_at as owed_for,
  -- payable means a worker can do something about it
  (c.provider_ref is not null and c.refund_attempts < 3) as payable,
  case
    when c.provider_ref is null then 'no_payment_reference'
    when c.refund_attempts >= 3 then 'attempts_exhausted'
    when c.refund_leased_until > now() then 'leased'
    else 'ready'
  end                 as state
from public.contributions c
where c.status = 'refunded'
  and c.refund_settled_at is null;

comment on view public.v_refunds_pending is
  'refunds recorded but not yet paid out, one row per debt, with whether a worker can pay it and why not. service_role only: it carries backer identity.';

revoke all on public.v_refunds_pending from anon, authenticated;
grant select on public.v_refunds_pending to service_role;
