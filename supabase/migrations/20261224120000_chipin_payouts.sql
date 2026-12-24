-- ============================================================================
-- chipin.build :: 0015 :: money out
-- ----------------------------------------------------------------------------
-- A payout is the only operation in this system that moves money away from
-- the platform, so it gets the strictest treatment:
--
--   * The ceiling is the LEDGER, never a stored balance column. There is no
--     number to drift and no number to trust.
--   * Requesting a payout debits the ledger immediately, into a per-project
--     holding account, so two concurrent requests cannot both pass.
--   * Confirming a payout is unique per payout id, enforced by an index, so a
--     retried transfer can never book twice.
--   * available_minor is allowed to go NEGATIVE. A refund after a payout is a
--     real thing that happens, and the books should say so rather than clamp.
-- ============================================================================

-- Two new booking kinds. Reserve at request, release or settle later.
alter type public.chipin_ledger_txn_kind add value if not exists 'payout_reserved';
alter type public.chipin_ledger_txn_kind add value if not exists 'payout_reversed';

do $$ begin
  create type public.chipin_payout_status as enum ('requested', 'paid', 'failed', 'cancelled');
exception when duplicate_object then null; end $$;

-- ---------------------------------------------------------- connect state ---
alter table public.profiles
  add column if not exists stripe_connect_id      text,
  add column if not exists connect_charges_enabled boolean not null default false,
  add column if not exists connect_payouts_enabled boolean not null default false,
  add column if not exists connect_updated_at      timestamptz;

comment on column public.profiles.connect_payouts_enabled is
  'Mirrored from Stripe account.updated. A payout is refused unless this is true.';

create unique index if not exists profiles_connect_id_unique
  on public.profiles (stripe_connect_id)
  where stripe_connect_id is not null;

-- ---------------------------------------------------------------- payouts ---
create table if not exists public.payouts (
  id                  uuid primary key default gen_random_uuid(),
  project_id          uuid not null references public.projects (id) on delete restrict,
  owner_id            uuid not null references public.profiles (id) on delete restrict,
  amount_minor        bigint not null check (amount_minor > 0),
  currency            text not null check (currency ~ '^[A-Z]{3}$'),
  status              public.chipin_payout_status not null default 'requested',
  idempotency_key     text not null check (char_length(idempotency_key) between 8 and 100),
  provider            text,
  provider_transfer_id text,
  failure_code        text,
  requested_at        timestamptz not null default now(),
  resolved_at         timestamptz,
  locked_until        timestamptz,
  locked_by           text,

  constraint payouts_idem unique (project_id, idempotency_key),
  constraint payouts_resolved_consistency
    check ((status in ('paid', 'failed', 'cancelled')) = (resolved_at is not null)),
  constraint payouts_paid_has_transfer
    check (status <> 'paid' or provider_transfer_id is not null)
);

-- One transfer can only ever settle one payout.
create unique index if not exists payouts_transfer_unique
  on public.payouts (provider, provider_transfer_id)
  where provider_transfer_id is not null;

create index if not exists payouts_project_idx on public.payouts (project_id, status);
create index if not exists payouts_requested_idx
  on public.payouts (requested_at) where status = 'requested';

-- ------------------------------------------------------------- settings -----
-- 0.25% + 25c per transfer means a $5 payout costs 26c (5.2%) and a $25 payout
-- costs 31c (1.2%). The floor is a batching policy, not a nicety.
alter table chipin.settings
  add column if not exists min_payout_minor integer not null default 2500;

alter table chipin.settings
  drop constraint if exists settings_min_payout_valid;
alter table chipin.settings
  add constraint settings_min_payout_valid check (min_payout_minor >= 0);

-- ------------------------------------------------------- ledger for payouts --
alter table chipin.ledger_transactions
  add column if not exists payout_id uuid references public.payouts (id) on delete restrict;

-- A payout books once per kind. 'payout' is the settlement leg, so a retried
-- transfer that tries to book twice is refused by the database.
create unique index if not exists ledger_txn_once_per_payout_kind
  on chipin.ledger_transactions (payout_id, kind)
  where payout_id is not null;

-- Two legs, payout-scoped. Deliberately separate from post_ledger_split rather
-- than widening its signature: the capture path is not worth the churn.
create or replace function chipin.post_payout_ledger(
  p_kind public.chipin_ledger_txn_kind,
  p_payout_id uuid,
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

  insert into chipin.ledger_transactions (kind, payout_id, project_id, currency, memo)
  values (p_kind, p_payout_id, p_project_id, p_currency, p_memo)
  returning id into v_txn;

  insert into chipin.ledger_entries (transaction_id, account_code, direction, amount_minor, currency)
  values (v_txn, p_debit_account,  'debit',  p_amount_minor, p_currency),
         (v_txn, p_credit_account, 'credit', p_amount_minor, p_currency);

  return v_txn;
end;
$$;

-- --------------------------------------------------------- balance helpers --
create or replace function chipin.account_balance_minor(p_account_code text, p_currency text)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(
    case when e.direction = 'credit' then e.amount_minor else -e.amount_minor end
  ), 0)
  from chipin.ledger_entries e
  where e.account_code = p_account_code
    and e.currency = p_currency;
$$;

create or replace function chipin.project_available_minor(p_project_id uuid)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select chipin.account_balance_minor(
    'project:' || p_project_id::text || ':available',
    (select p.currency from public.projects p where p.id = p_project_id)
  );
$$;

create or replace function chipin.project_held_minor(p_project_id uuid)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select chipin.account_balance_minor(
    'project:' || p_project_id::text || ':payouts_pending',
    (select p.currency from public.projects p where p.id = p_project_id)
  );
$$;

-- ---------------------------------------------------------------- guards ----
create or replace function chipin.guard_payout()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.project_id      is distinct from old.project_id
  or new.owner_id        is distinct from old.owner_id
  or new.amount_minor    is distinct from old.amount_minor
  or new.currency        is distinct from old.currency
  or new.idempotency_key is distinct from old.idempotency_key
  or new.requested_at    is distinct from old.requested_at then
    raise exception 'payout terms are immutable (id %)', old.id using errcode = '23514';
  end if;

  if new.status is distinct from old.status then
    if not (old.status = 'requested' and new.status in ('paid', 'failed', 'cancelled')) then
      raise exception 'invalid payout transition % -> %', old.status, new.status
        using errcode = '23514';
    end if;
  end if;

  if old.provider_transfer_id is not null
     and new.provider_transfer_id is distinct from old.provider_transfer_id then
    raise exception 'transfer id is set once (payout %)', old.id using errcode = '23514';
  end if;

  return new;
end;
$$;

drop trigger if exists payouts_guard on public.payouts;
create trigger payouts_guard
  before update on public.payouts
  for each row execute function chipin.guard_payout();

-- ------------------------------------------------------------- requesting ---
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
declare
  v_uid      uuid := auth.uid();
  v_proj     public.projects;
  v_owner    public.profiles;
  v_settings chipin.settings;
  v_existing public.payouts;
  v_available bigint;
  v_row      public.payouts;
begin
  if v_uid is null then
    raise exception 'sign in to request a payout' using errcode = '42501';
  end if;
  if p_amount_minor is null or p_amount_minor <= 0 then
    raise exception 'amount must be positive' using errcode = '22023';
  end if;
  if p_idempotency_key is null or char_length(p_idempotency_key) < 8 then
    raise exception 'idempotency_key must be at least 8 characters' using errcode = '22023';
  end if;

  -- The project row is the lock. Two concurrent requests serialise here, so
  -- the balance read below cannot be stale.
  select * into v_proj from public.projects where id = p_project_id for update;
  if v_proj.id is null then
    raise exception 'project not found' using errcode = 'P0002';
  end if;
  if v_proj.owner_id <> v_uid then
    raise exception 'only the project owner can request a payout' using errcode = '42501';
  end if;

  select * into v_existing from public.payouts
  where project_id = p_project_id and idempotency_key = p_idempotency_key;
  if v_existing.id is not null then
    return v_existing;
  end if;

  select * into v_owner from public.profiles where id = v_proj.owner_id;
  if not coalesce(v_owner.connect_payouts_enabled, false) then
    raise exception 'finish Stripe onboarding before requesting a payout' using errcode = '22023';
  end if;

  select * into v_settings from chipin.settings where id;
  if p_amount_minor < v_settings.min_payout_minor then
    raise exception 'the minimum payout is % %; this request is % %',
      v_settings.min_payout_minor, v_proj.currency, p_amount_minor, v_proj.currency
      using errcode = '22023';
  end if;

  v_available := chipin.project_available_minor(p_project_id);
  if p_amount_minor > v_available then
    raise exception 'only % % is available to pay out', v_available, v_proj.currency
      using errcode = '22023';
  end if;

  insert into public.payouts (project_id, owner_id, amount_minor, currency, idempotency_key)
  values (p_project_id, v_proj.owner_id, p_amount_minor, v_proj.currency, p_idempotency_key)
  returning * into v_row;

  -- Move the money out of 'available' immediately, into this project's own
  -- holding account. It is still the project's money, just no longer spendable
  -- twice.
  perform chipin.post_payout_ledger(
    'payout_reserved', v_row.id, p_project_id, v_row.currency, 'payout requested',
    'project:' || p_project_id::text || ':available',
    'project:' || p_project_id::text || ':payouts_pending',
    v_row.amount_minor);

  perform chipin.emit_event(
    'payout.requested', 'payout', v_row.id,
    jsonb_build_object(
      'project_id', p_project_id,
      'amount_minor', v_row.amount_minor,
      'currency', v_row.currency
    )
  );

  return v_row;
end;
$$;

-- --------------------------------------------------------------- releasing --
-- Shared by fail_payout and cancel_payout: give the money back to 'available'.
create or replace function chipin.release_payout(
  p_payout_id uuid,
  p_status public.chipin_payout_status,
  p_reason text
)
returns public.payouts
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_p public.payouts;
begin
  select * into v_p from public.payouts where id = p_payout_id for update;
  if v_p.id is null then
    raise exception 'payout not found' using errcode = 'P0002';
  end if;
  if v_p.status <> 'requested' then
    raise exception 'only a requested payout can be released (current: %)', v_p.status
      using errcode = '22023';
  end if;

  update public.payouts
     set status = p_status,
         failure_code = p_reason,
         resolved_at = now(),
         locked_by = null,
         locked_until = null
   where id = v_p.id
  returning * into v_p;

  perform chipin.post_payout_ledger(
    'payout_reversed', v_p.id, v_p.project_id, v_p.currency, coalesce(p_reason, 'payout released'),
    'project:' || v_p.project_id::text || ':payouts_pending',
    'project:' || v_p.project_id::text || ':available',
    v_p.amount_minor);

  perform chipin.emit_event(
    'payout.' || p_status::text, 'payout', v_p.id,
    jsonb_build_object('project_id', v_p.project_id, 'amount_minor', v_p.amount_minor,
                       'currency', v_p.currency, 'reason', p_reason));

  return v_p;
end;
$$;

create or replace function public.fail_payout(p_payout_id uuid, p_reason text default null)
returns public.payouts
language plpgsql security definer set search_path = ''
as $$
begin
  perform chipin.require_service_role();
  return chipin.release_payout(p_payout_id, 'failed', p_reason);
end;
$$;

create or replace function public.cancel_payout(p_payout_id uuid)
returns public.payouts
language plpgsql security definer set search_path = ''
as $$
declare
  v_p public.payouts;
begin
  select * into v_p from public.payouts where id = p_payout_id;
  if v_p.id is null then
    raise exception 'payout not found' using errcode = 'P0002';
  end if;
  if auth.uid() is null or v_p.owner_id <> auth.uid() then
    raise exception 'only the project owner can cancel a payout' using errcode = '42501';
  end if;
  return chipin.release_payout(p_payout_id, 'cancelled', 'cancelled by owner');
end;
$$;

-- --------------------------------------------------------------- settling ---
create or replace function public.claim_payouts(
  p_worker text,
  p_limit integer default 20,
  p_lock_seconds integer default 120
)
returns table (
  payout_id uuid,
  project_id uuid,
  amount_minor bigint,
  currency text,
  connect_account_id text
)
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform chipin.require_service_role();
  if p_limit is null or p_limit <= 0 or p_limit > 200 then
    raise exception 'limit must be between 1 and 200' using errcode = '22023';
  end if;

  return query
  with ready as (
    select p.id from public.payouts p
    where p.status = 'requested'
      and (p.locked_until is null or p.locked_until <= now())
    order by p.requested_at
    limit p_limit
    for update skip locked
  ),
  claimed as (
    update public.payouts p
       set locked_until = now() + make_interval(secs => p_lock_seconds::double precision),
           locked_by = p_worker
      from ready
     where p.id = ready.id
    returning p.id, p.project_id, p.amount_minor, p.currency, p.owner_id
  )
  select c.id, c.project_id, c.amount_minor, c.currency, pr.stripe_connect_id
  from claimed c
  join public.profiles pr on pr.id = c.owner_id;
end;
$$;

create or replace function public.confirm_payout(
  p_payout_id uuid,
  p_provider text,
  p_provider_transfer_id text
)
returns public.payouts
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_p public.payouts;
begin
  perform chipin.require_service_role();

  select * into v_p from public.payouts where id = p_payout_id for update;
  if v_p.id is null then
    raise exception 'payout not found' using errcode = 'P0002';
  end if;
  if v_p.status <> 'requested' then
    raise exception 'only a requested payout can be settled (current: %)', v_p.status
      using errcode = '22023';
  end if;

  update public.payouts
     set status = 'paid',
         provider = p_provider,
         provider_transfer_id = p_provider_transfer_id,
         resolved_at = now(),
         locked_by = null,
         locked_until = null
   where id = v_p.id
  returning * into v_p;

  -- Money leaves the platform here. The unique index on (payout_id, 'payout')
  -- is what makes a retried transfer impossible to book twice.
  perform chipin.post_payout_ledger(
    'payout', v_p.id, v_p.project_id, v_p.currency, 'payout settled',
    'project:' || v_p.project_id::text || ':payouts_pending',
    'platform:clearing',
    v_p.amount_minor);

  perform chipin.emit_event(
    'payout.paid', 'payout', v_p.id,
    jsonb_build_object('project_id', v_p.project_id, 'amount_minor', v_p.amount_minor,
                       'currency', v_p.currency, 'transfer_id', p_provider_transfer_id));

  return v_p;
end;
$$;

create or replace function public.set_connect_account(
  p_profile_id uuid,
  p_account_id text,
  p_charges_enabled boolean,
  p_payouts_enabled boolean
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
  update public.profiles
     set stripe_connect_id = p_account_id,
         connect_charges_enabled = coalesce(p_charges_enabled, false),
         connect_payouts_enabled = coalesce(p_payouts_enabled, false),
         connect_updated_at = now()
   where id = p_profile_id
  returning * into v_p;
  if v_p.id is null then
    raise exception 'profile not found' using errcode = 'P0002';
  end if;
  return v_p;
end;
$$;

-- ---------------------------------------------------------------- views -----
create or replace view chipin.v_project_balance
with (security_invoker = false) as
select
  p.id                                   as project_id,
  p.owner_id,
  p.slug,
  p.title,
  p.status,
  p.currency,
  chipin.project_available_minor(p.id)   as available_minor,
  chipin.project_held_minor(p.id)        as held_minor,
  coalesce(po.paid_out_minor, 0)::bigint as paid_out_minor,
  coalesce(po.payout_count, 0)           as payout_count,
  (select s.min_payout_minor from chipin.settings s where s.id) as min_payout_minor
from public.projects p
left join (
  select project_id,
         sum(amount_minor)::bigint as paid_out_minor,
         count(*)::bigint          as payout_count
  from public.payouts
  where status = 'paid'
  group by project_id
) po on po.project_id = p.id;

comment on view chipin.v_project_balance is
  'available_minor is derived from the ledger and may be negative after a refund that follows a payout.';

create or replace view public.v_project_balance
with (security_invoker = false) as
select * from chipin.v_project_balance where status <> 'draft';

-- ------------------------------------------------------------------ rls -----
alter table public.payouts enable row level security;

drop policy if exists payouts_select_own on public.payouts;
create policy payouts_select_own on public.payouts
  for select to authenticated
  using (owner_id = auth.uid());

-- No insert, update or delete policy: the only way in is request_payout().

-- --------------------------------------------------------------- grants -----
revoke all on public.payouts from anon, authenticated;
grant select on public.payouts to authenticated;
grant select on public.v_project_balance to anon, authenticated;

revoke all on function public.request_payout(uuid, bigint, text) from public, anon, authenticated;
grant execute on function public.request_payout(uuid, bigint, text) to authenticated;

revoke all on function public.cancel_payout(uuid) from public, anon, authenticated;
grant execute on function public.cancel_payout(uuid) to authenticated;

revoke all on function public.claim_payouts(text, integer, integer) from public, anon, authenticated;
grant execute on function public.claim_payouts(text, integer, integer) to service_role;

revoke all on function public.confirm_payout(uuid, text, text) from public, anon, authenticated;
grant execute on function public.confirm_payout(uuid, text, text) to service_role;

revoke all on function public.fail_payout(uuid, text) from public, anon, authenticated;
grant execute on function public.fail_payout(uuid, text) to service_role;

revoke all on function public.set_connect_account(uuid, text, boolean, boolean) from public, anon, authenticated;
grant execute on function public.set_connect_account(uuid, text, boolean, boolean) to service_role;

revoke all on function chipin.post_payout_ledger(public.chipin_ledger_txn_kind, uuid, uuid, text, text, text, text, bigint) from public, anon, authenticated;
revoke all on function chipin.account_balance_minor(text, text) from public, anon, authenticated;
revoke all on function chipin.project_available_minor(uuid) from public, anon, authenticated;
revoke all on function chipin.project_held_minor(uuid) from public, anon, authenticated;
revoke all on function chipin.release_payout(uuid, public.chipin_payout_status, text) from public, anon, authenticated;
