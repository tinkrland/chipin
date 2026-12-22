-- ============================================================================
-- chipin.build :: 0004 :: internal ledger, provider events, outbox
-- ----------------------------------------------------------------------------
-- Everything in the chipin schema is invisible to the API roles. It exists so
-- that money movement is auditable and replay-safe:
--
--   ledger_transactions / ledger_entries : double-entry, append-only.
--   payment_events                       : webhook idempotency (unique per
--                                          provider event id, forever).
--   domain_events                        : append-only outbox. Emails,
--                                          notifications, Discord pings and
--                                          analytics all read from here, so a
--                                          payment is never double-announced
--                                          and a failed side effect can be
--                                          retried without touching money.
--
-- Account codes used by the core flows:
--   platform:clearing            money in transit / held by the processor
--   project:<uuid>:available     money a project can actually spend
--   platform:fees                chipin's cut (not enabled in v1, reserved)
-- ============================================================================

create table if not exists chipin.ledger_transactions (
  id               uuid primary key default gen_random_uuid(),
  kind             public.chipin_ledger_txn_kind not null,
  contribution_id  uuid references public.contributions (id) on delete restrict,
  project_id       uuid references public.projects (id) on delete restrict,
  currency         text not null,
  memo             text,
  created_at       timestamptz not null default now(),

  constraint ledger_txn_currency_format check (currency ~ '^[A-Z]{3}$'),
  -- One contribution can be booked once per kind: a second 'contribution'
  -- txn or a second 'refund' txn for the same row is a bug, and the DB
  -- refuses it even if application code is wrong.
  constraint ledger_txn_once_per_kind unique (contribution_id, kind)
);

create table if not exists chipin.ledger_entries (
  id              bigserial primary key,
  transaction_id  uuid not null references chipin.ledger_transactions (id) on delete restrict,
  account_code    text not null,
  direction       public.chipin_ledger_direction not null,
  amount_minor    bigint not null,
  currency        text not null,
  created_at      timestamptz not null default now(),

  constraint ledger_entries_amount_valid check (amount_minor > 0),
  constraint ledger_entries_currency_format check (currency ~ '^[A-Z]{3}$'),
  constraint ledger_entries_account_format check (account_code ~ '^[a-z]+(:[a-z0-9:_-]+)?$')
);

create index if not exists ledger_entries_txn_idx
  on chipin.ledger_entries (transaction_id);
create index if not exists ledger_entries_account_idx
  on chipin.ledger_entries (account_code);

-- Append-only: no UPDATE, no DELETE, ever.
create or replace function chipin.forbid_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception '% is append-only; % is not permitted', tg_table_name, tg_op
    using errcode = '42501';
end;
$$;

drop trigger if exists ledger_entries_append_only on chipin.ledger_entries;
create trigger ledger_entries_append_only
  before update or delete on chipin.ledger_entries
  for each row execute function chipin.forbid_mutation();

drop trigger if exists ledger_transactions_append_only on chipin.ledger_transactions;
create trigger ledger_transactions_append_only
  before update or delete on chipin.ledger_transactions
  for each row execute function chipin.forbid_mutation();

-- Balance enforcement. Deferred to commit so a function can write both legs
-- inside one transaction without ordering games.
create or replace function chipin.assert_txn_balanced()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_debit   bigint;
  v_credit  bigint;
  v_currencies integer;
begin
  select
    coalesce(sum(amount_minor) filter (where direction = 'debit'), 0),
    coalesce(sum(amount_minor) filter (where direction = 'credit'), 0),
    count(distinct currency)
    into v_debit, v_credit, v_currencies
  from chipin.ledger_entries
  where transaction_id = new.transaction_id;

  if v_currencies > 1 then
    raise exception 'ledger transaction % mixes currencies', new.transaction_id
      using errcode = '23514';
  end if;

  if v_debit <> v_credit then
    raise exception 'unbalanced ledger transaction %: debits=% credits=%',
      new.transaction_id, v_debit, v_credit
      using errcode = '23514';
  end if;

  return null;
end;
$$;

drop trigger if exists ledger_entries_balanced on chipin.ledger_entries;
create constraint trigger ledger_entries_balanced
  after insert on chipin.ledger_entries
  deferrable initially deferred
  for each row execute function chipin.assert_txn_balanced();

-- ---------------------------------------------------------- payment events --
create table if not exists chipin.payment_events (
  id               uuid primary key default gen_random_uuid(),
  provider         text not null,
  provider_event_id text not null,
  contribution_id  uuid references public.contributions (id) on delete restrict,
  kind             text not null,
  amount_minor     bigint,
  payload          jsonb not null default '{}'::jsonb,
  received_at      timestamptz not null default now(),
  processed_at     timestamptz,
  outcome          text,
  reason           text,

  constraint payment_events_kind_valid
    check (kind in ('payment_succeeded', 'payment_failed', 'refund_succeeded')),
  -- Webhook idempotency at the storage layer. Replaying a provider event is
  -- physically impossible, which is what makes the money math safe.
  constraint payment_events_provider_unique
    unique (provider, provider_event_id)
);

create index if not exists payment_events_contribution_idx
  on chipin.payment_events (contribution_id);

-- ------------------------------------------------------------ domain events --
create table if not exists chipin.domain_events (
  id              bigserial primary key,
  type            text not null,
  aggregate_type  text not null,
  aggregate_id    uuid not null,
  payload         jsonb not null default '{}'::jsonb,
  created_at      timestamptz not null default now()
);

create index if not exists domain_events_created_idx
  on chipin.domain_events (created_at);
create index if not exists domain_events_aggregate_idx
  on chipin.domain_events (aggregate_type, aggregate_id);

drop trigger if exists domain_events_append_only on chipin.domain_events;
create trigger domain_events_append_only
  before update or delete on chipin.domain_events
  for each row execute function chipin.forbid_mutation();

-- --------------------------------------------------------------- privileges --
revoke all on schema chipin from public;
do $$ begin
  execute 'revoke all on schema chipin from anon, authenticated';
exception when undefined_object then null; end $$;
