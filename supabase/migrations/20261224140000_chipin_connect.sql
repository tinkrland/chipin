-- ============================================================================
-- chipin.build :: 0016 :: Connect onboarding state
-- ----------------------------------------------------------------------------
-- Mirrors what Stripe knows about a builder's connected account, so the
-- dashboard can say "you can be paid" or "you still owe us a document"
-- without a live API call on every page load.
--
-- Nothing here decides whether money can move. request_payout already refuses
-- unless connect_payouts_enabled is true; this migration only keeps that flag
-- honest and adds the detail needed to act on it.
-- ============================================================================

alter table public.profiles
  add column if not exists connect_details_submitted boolean not null default false,
  add column if not exists connect_requirements_due text[],
  add column if not exists connect_disabled_reason text,
  add column if not exists connect_onboarded_at timestamptz;

comment on column public.profiles.connect_requirements_due is
  'requirements.currently_due from Stripe. Empty or null means nothing is outstanding.';
comment on column public.profiles.connect_onboarded_at is
  'First moment payouts became enabled. Set once; it is a milestone, not a state.';

-- ------------------------------------------------------------- set once -----
-- A profile points at one connected account for life. Swapping it would orphan
-- every transfer already made against the old one, so the DB refuses it.
create or replace function chipin.guard_profile_connect()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if old.stripe_connect_id is not null
     and new.stripe_connect_id is distinct from old.stripe_connect_id then
    raise exception 'connected account is set once (profile %)', old.id
      using errcode = '23514';
  end if;

  -- The onboarding milestone is recorded once and never rewritten.
  if old.connect_onboarded_at is not null
     and new.connect_onboarded_at is distinct from old.connect_onboarded_at then
    raise exception 'onboarding milestone is immutable (profile %)', old.id
      using errcode = '23514';
  end if;

  return new;
end;
$$;

drop trigger if exists profiles_connect_guard on public.profiles;
create trigger profiles_connect_guard
  before update on public.profiles
  for each row execute function chipin.guard_profile_connect();

-- ---------------------------------------------------------------- attach ----
create or replace function public.attach_connect_account(
  p_profile_id uuid,
  p_account_id text
)
returns public.profiles
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_p public.profiles;
begin
  perform chipin.require_service_role();

  if p_account_id is null or btrim(p_account_id) = '' then
    raise exception 'a connected account id is required' using errcode = '22023';
  end if;

  select * into v_p from public.profiles where id = p_profile_id for update;
  if v_p.id is null then
    raise exception 'profile not found' using errcode = 'P0002';
  end if;

  -- Idempotent: the onboarding function may retry after a network blip.
  if v_p.stripe_connect_id is not null then
    if v_p.stripe_connect_id = p_account_id then
      return v_p;
    end if;
    raise exception 'profile % already has a connected account', p_profile_id
      using errcode = '23505';
  end if;

  update public.profiles
     set stripe_connect_id = p_account_id,
         connect_updated_at = now()
   where id = p_profile_id
  returning * into v_p;

  return v_p;
end;
$$;

revoke all on function public.attach_connect_account(uuid, text) from public, anon, authenticated;
grant execute on function public.attach_connect_account(uuid, text) to service_role;

-- ---------------------------------------------------------------- mirror ----
-- Replaces the 4-argument version. The webhook passes the extra fields from
-- account.updated; anything it omits keeps its current value.
drop function if exists public.set_connect_account(uuid, text, boolean, boolean);

create or replace function public.set_connect_account(
  p_profile_id uuid,
  p_account_id text,
  p_charges_enabled boolean,
  p_payouts_enabled boolean,
  p_details_submitted boolean default null,
  p_requirements_due text[] default null,
  p_disabled_reason text default null
)
returns public.profiles
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_p public.profiles;
begin
  perform chipin.require_service_role();

  select * into v_p from public.profiles where id = p_profile_id for update;
  if v_p.id is null then
    raise exception 'profile not found' using errcode = 'P0002';
  end if;
  if v_p.stripe_connect_id is distinct from p_account_id then
    raise exception 'account % is not attached to profile %', p_account_id, p_profile_id
      using errcode = '22023';
  end if;

  update public.profiles
     set connect_charges_enabled   = coalesce(p_charges_enabled, false),
         connect_payouts_enabled   = coalesce(p_payouts_enabled, false),
         connect_details_submitted = coalesce(p_details_submitted, connect_details_submitted),
         connect_requirements_due  = p_requirements_due,
         connect_disabled_reason   = p_disabled_reason,
         -- The first time payouts are enabled is a one-way milestone.
         connect_onboarded_at = case
           when coalesce(p_payouts_enabled, false) and connect_onboarded_at is null
             then now()
           else connect_onboarded_at
         end,
         connect_updated_at = now()
   where id = p_profile_id
  returning * into v_p;

  return v_p;
end;
$$;

revoke all on function public.set_connect_account(uuid, text, boolean, boolean, boolean, text[], text)
  from public, anon, authenticated;
grant execute on function public.set_connect_account(uuid, text, boolean, boolean, boolean, text[], text)
  to service_role;

-- ---------------------------------------------------------------- status ----
-- One row per builder, for the dashboard. Deliberately does not include the
-- account id: nothing outside the server needs it.
create or replace view chipin.v_connect_status
with (security_invoker = false) as
select
  p.id                                              as profile_id,
  p.handle,
  (p.stripe_connect_id is not null)                 as account_created,
  p.connect_details_submitted,
  p.connect_charges_enabled,
  p.connect_payouts_enabled,
  coalesce(array_length(p.connect_requirements_due, 1), 0) as requirements_outstanding,
  p.connect_requirements_due,
  p.connect_disabled_reason,
  p.connect_onboarded_at,
  p.connect_updated_at,
  -- The single question the UI actually asks.
  (p.stripe_connect_id is not null and p.connect_payouts_enabled) as can_receive_payouts
from public.profiles p;

comment on view chipin.v_connect_status is
  'Onboarding state for a builder dashboard. No account id, no secrets.';
