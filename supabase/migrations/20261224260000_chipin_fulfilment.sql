-- ============================================================================
-- chipin.build :: 0026 :: fulfilment, the purchase that ends a plan
-- ----------------------------------------------------------------------------
-- 0024 held money on an item and let the owner ask for it to leave. 0025 named
-- the places it may leave to and the arithmetic that says what a budget buys.
-- neither of them buys anything. a disbursement could sit in 'requested'
-- forever, holding money in disbursed_pending with nothing to move it.
--
-- this slice closes that, and it closes it with a record rather than a status
-- flip. a plan is not a purchase: the quote in 0025 says what SHOULD be bought,
-- and chipin.purchases says what WAS bought, at which payee, against which
-- offer, for how much. settle_disbursement can then be the boring ending it
-- should always have been, because the interesting facts live in their own
-- append-only row.
--
-- four parts:
--
--   1. the seam. a vendor destination must be a payee in the item's frozen
--      set, so 'gmicloud' is a destination and 'some vendor' is not.
--   2. the plan. plan_disbursement() answers, without raising, what this
--      disbursement would buy today. it does not raise because a worker asking
--      "can i buy this" needs a reason back, not an exception to parse.
--   3. the lease. claims are exclusive and expire, so two workers cannot both
--      buy the same bucket. attempts are capped low because the retry risk
--      here is a double purchase, not a late email.
--   4. the purchase. record_purchase() recomputes the cost from the offer
--      rather than trusting the caller, splits the ledger between what was
--      spent and what goes back, and settles in the same transaction.
-- ============================================================================
\set ON_ERROR_STOP on

-- ----------------------------------------------------------------------------
-- 1. the seam: a vendor destination is a payee, not a string
-- ----------------------------------------------------------------------------
-- backwards compatible on purpose. an item with no payees (everything built
-- before 0025, and every reimbursement bucket) keeps its free-text reference.
-- the guard only speaks when the item has said where it may be paid.
create or replace function chipin.guard_disbursement_destination()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.destination_kind = 'vendor'
     and exists (select 1 from public.item_payees ip where ip.item_id = new.item_id)
     and not exists (
       select 1 from public.item_payees ip
       where ip.item_id = new.item_id
         and ip.payee_slug = new.destination_ref
     )
  then
    raise exception 'this bucket is paid at %, not %',
      (select string_agg(ip.payee_slug, ', ' order by ip.payee_slug)
         from public.item_payees ip where ip.item_id = new.item_id),
      new.destination_ref
      using errcode = '23514';
  end if;

  return new;
end;
$$;

drop trigger if exists disbursements_destination_seam on chipin.disbursements;
create trigger disbursements_destination_seam
  before insert on chipin.disbursements
  for each row execute function chipin.guard_disbursement_destination();

-- ----------------------------------------------------------------------------
-- 2. the plan
-- ----------------------------------------------------------------------------
-- the quote from 0025 answers "which payee in the set delivers the most". a
-- disbursement has already named its payee, so the question narrows to "what
-- does THIS payee deliver for THIS money". same arithmetic, one payee.
--
-- dropping the two-argument form rather than overloading it: a defaulted third
-- argument would leave both signatures alive, and an exact two-argument match
-- would quietly win over the one with the payee filter.
drop view if exists public.v_item_purchase;
drop function if exists chipin.purchase_quote(uuid, bigint);

create or replace function chipin.purchase_quote(
  p_item_id      uuid,
  p_budget_minor bigint default null,
  p_payee_slug   text default null
) returns table (
  offer_id         uuid,
  payee_slug       text,
  resource_key     text,
  unit_label       text,
  unit_scale       integer,
  delivered_scaled bigint,
  cost_minor       bigint
)
language plpgsql
stable
set search_path = ''
as $$
declare
  v_budget bigint;
  v_key    text;
begin
  -- a budget beyond this is a bug, not a purchase. clamping keeps the binary
  -- search's multiplication inside int8.
  v_budget := least(
    greatest(coalesce(p_budget_minor, chipin.item_escrow_minor(p_item_id)), 0),
    1000000000000::bigint
  );

  if v_budget <= 0 then
    return;
  end if;

  v_key := chipin.item_payee_key(p_item_id);

  return query
  with newest as (
    select distinct on (o.payee_slug, o.resource_key) o.*
    from public.payee_offers o
    where o.resource_key = v_key
    order by o.payee_slug, o.resource_key, o.captured_at desc, o.id desc
  ),
  eligible as (
    select n.*
    from newest n
    join public.item_payees ip on ip.payee_slug = n.payee_slug
    where ip.item_id = p_item_id
      and (p_payee_slug is null or n.payee_slug = p_payee_slug)
  ),
  priced as (
    select e.id,
           e.payee_slug,
           e.resource_key,
           e.unit_label,
           e.unit_scale,
           chipin.offer_delivered_scaled(
             e.unit_price_minor, e.unit_scale, e.fee_bps, e.fee_min_minor,
             e.min_purchase_minor, v_budget
           ) as delivered_scaled,
           e.unit_price_minor,
           e.fee_bps,
           e.fee_min_minor
    from eligible e
  )
  select p.id,
         p.payee_slug,
         p.resource_key,
         p.unit_label,
         p.unit_scale,
         p.delivered_scaled,
         chipin.offer_cost_minor(
           p.unit_price_minor, p.unit_scale, p.fee_bps, p.fee_min_minor,
           p.delivered_scaled
         ) as cost_minor
  from priced p
  where p.delivered_scaled > 0
  order by p.delivered_scaled desc, cost_minor asc, p.payee_slug asc
  limit 1;
end;
$$;

revoke all on function chipin.purchase_quote(uuid, bigint, text) from public;
grant execute on function chipin.purchase_quote(uuid, bigint, text) to anon, authenticated;

create or replace view public.v_item_purchase as
select
  i.id                                              as item_id,
  i.project_id,
  i.title,
  i.gift_kind,
  i.binding_scope,
  i.resource_key,
  i.unit_label,
  i.unit_scale,
  i.unit_price_minor,
  (select count(*) from public.item_payees ip where ip.item_id = i.id)
                                                    as payee_count,
  (select array_agg(ip.payee_slug order by ip.payee_slug)
     from public.item_payees ip where ip.item_id = i.id)
                                                    as payee_slugs,
  q.payee_slug                                      as quote_payee_slug,
  q.delivered_scaled                                as quote_delivered_scaled,
  q.cost_minor                                      as quote_cost_minor
from public.resource_items i
left join lateral (
  select * from chipin.purchase_quote(i.id)
) q on true;

comment on view public.v_item_purchase is
  'One row per item: how tightly it is bound, where it may be paid, and what the current escrow would buy today.';

grant select on public.v_item_purchase to anon, authenticated;

-- the plan never raises. a worker asking "can i buy this" needs a reason, not
-- an exception to parse, and a reason is something a test can assert on.
create or replace function chipin.plan_disbursement(
  p_disbursement_id uuid
) returns table (
  ok               boolean,
  reason           text,
  payee_slug       text,
  offer_id         uuid,
  cost_minor       bigint,
  delivered_scaled bigint,
  unit_label       text,
  unit_scale       integer
)
language plpgsql
stable
set search_path = ''
as $$
declare
  v_d    chipin.disbursements;
  v_item public.resource_items;
  v_q    record;
begin
  select * into v_d from chipin.disbursements where id = p_disbursement_id;

  if v_d.id is null then
    return query select false, 'not_found'::text, null::text, null::uuid,
                        null::bigint, null::bigint, null::text, null::integer;
    return;
  end if;

  if v_d.status <> 'requested' then
    return query select false, ('not_open:' || v_d.status)::text, null::text, null::uuid,
                        null::bigint, null::bigint, null::text, null::integer;
    return;
  end if;

  -- a reimbursement pays a person, so there is no offer to buy and nothing to
  -- plan. it is a transfer, and it stays on the settle path it already had.
  if v_d.destination_kind <> 'vendor' then
    return query select false, 'not_a_purchase'::text, null::text, null::uuid,
                        null::bigint, null::bigint, null::text, null::integer;
    return;
  end if;

  select * into v_item from public.resource_items where id = v_d.item_id;

  if not exists (
    select 1 from public.item_payees ip
    where ip.item_id = v_d.item_id and ip.payee_slug = v_d.destination_ref
  ) then
    return query select false, 'payee_not_in_set'::text, v_d.destination_ref, null::uuid,
                        null::bigint, null::bigint, null::text, null::integer;
    return;
  end if;

  select * into v_q
  from chipin.purchase_quote(v_d.item_id, v_d.amount_minor, v_d.destination_ref);

  if v_q.offer_id is null then
    -- the payee is in the set but its offer cannot fill this amount: either the
    -- minimum is above it or there is no current price. that is ours to fix,
    -- not the owner's, so the worker releases rather than failing the request.
    return query select false,
                        case
                          when exists (select 1 from public.payee_offers o
                                        where o.payee_slug = v_d.destination_ref
                                          and o.resource_key = chipin.item_payee_key(v_d.item_id))
                          then 'below_minimum' else 'no_offer' end::text,
                        v_d.destination_ref, null::uuid, null::bigint, null::bigint,
                        null::text, null::integer;
    return;
  end if;

  return query select true, null::text, v_q.payee_slug, v_q.offer_id, v_q.cost_minor,
                      v_q.delivered_scaled, v_q.unit_label, v_q.unit_scale;
end;
$$;

comment on function chipin.plan_disbursement(uuid) is
  'What this disbursement would buy today, at the payee it already named. Never raises; says why instead.';

-- ----------------------------------------------------------------------------
-- 3. the lease
-- ----------------------------------------------------------------------------
alter table chipin.disbursements
  add column if not exists claimed_by        text,
  add column if not exists claimed_at        timestamptz,
  add column if not exists claim_expires_at  timestamptz,
  add column if not exists attempts          integer not null default 0,
  add column if not exists last_error        text;

alter table chipin.disbursements
  drop constraint if exists disbursements_attempts_valid;

alter table chipin.disbursements
  add constraint disbursements_attempts_valid check (attempts >= 0);

create index if not exists disbursements_claimable_idx
  on chipin.disbursements (requested_at)
  where status = 'requested';

create or replace function public.claim_disbursements(
  p_worker        text,
  p_limit         integer default 10,
  p_lease_seconds integer default 300,
  p_max_attempts  integer default 3
) returns setof chipin.disbursements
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

  -- skip locked, so two workers draining at once take different rows instead
  -- of colliding. a live lease is invisible; an expired one is claimable again,
  -- which is how a crashed worker's work comes back without a reaper.
  return query
  update chipin.disbursements d
     set claimed_by = btrim(p_worker),
         claimed_at = now(),
         claim_expires_at = now() + make_interval(secs => p_lease_seconds),
         attempts = d.attempts + 1
   where d.id in (
     select c.id
     from chipin.disbursements c
     where c.status = 'requested'
       and c.destination_kind = 'vendor'
       and c.attempts < p_max_attempts
       and (c.claim_expires_at is null or c.claim_expires_at < now())
     order by c.requested_at
     for update skip locked
     limit p_limit
   )
  returning d.*;
end;
$$;

revoke all on function public.claim_disbursements(text, integer, integer, integer) from public;
grant execute on function public.claim_disbursements(text, integer, integer, integer) to service_role;

-- ----------------------------------------------------------------------------
-- 4. the purchase
-- ----------------------------------------------------------------------------
create table if not exists chipin.purchases (
  id               uuid primary key default gen_random_uuid(),
  disbursement_id  uuid not null references chipin.disbursements (id) on delete restrict,
  item_id          uuid not null references public.resource_items (id) on delete restrict,
  payee_slug       text not null references public.payees (slug) on delete restrict,
  offer_id         uuid not null references public.payee_offers (id) on delete restrict,
  cost_minor       bigint not null,
  delivered_scaled bigint not null,
  unit_label       text not null,
  unit_scale       integer not null,
  external_ref     text,
  created_at       timestamptz not null default now(),

  -- one purchase per disbursement. this is the guard that makes a double buy
  -- impossible rather than unlikely.
  constraint purchases_once_per_disbursement unique (disbursement_id),
  constraint purchases_cost_positive check (cost_minor > 0),
  constraint purchases_delivered_positive check (delivered_scaled > 0),
  constraint purchases_external_ref_len
    check (external_ref is null or char_length(btrim(external_ref)) between 1 and 200)
);

create index if not exists purchases_item_idx on chipin.purchases (item_id);

comment on table chipin.purchases is
  'What was actually bought. append-only, one row per disbursement, priced from the offer rather than from the caller.';

create or replace function chipin.guard_purchase()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'purchases are append-only' using errcode = '42501';
end;
$$;

drop trigger if exists purchases_guard on chipin.purchases;
create trigger purchases_guard
  before update or delete on chipin.purchases
  for each row execute function chipin.guard_purchase();

create or replace function public.record_purchase(
  p_disbursement_id  uuid,
  p_offer_id         uuid,
  p_delivered_scaled bigint,
  p_external_ref     text default null
) returns chipin.purchases
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_d       chipin.disbursements;
  v_offer   public.payee_offers;
  v_key     text;
  v_cost    bigint;
  v_left    bigint;
  v_row     chipin.purchases;
begin
  perform chipin.require_service_role();

  select * into v_d from chipin.disbursements where id = p_disbursement_id for update;
  if v_d.id is null then
    raise exception 'disbursement not found' using errcode = 'P0002';
  end if;
  if v_d.status <> 'requested' then
    raise exception 'only a requested disbursement can be bought (current: %)', v_d.status
      using errcode = '22023';
  end if;
  if v_d.destination_kind <> 'vendor' then
    raise exception 'a % is not a purchase', v_d.destination_kind using errcode = '22023';
  end if;
  if p_delivered_scaled is null or p_delivered_scaled <= 0 then
    raise exception 'a purchase has to deliver something' using errcode = '22023';
  end if;

  select * into v_offer from public.payee_offers where id = p_offer_id;
  if v_offer.id is null then
    raise exception 'offer not found' using errcode = 'P0002';
  end if;

  -- the offer has to be one this item was allowed to buy, at the payee the
  -- disbursement named. an offer from another payee is a different purchase.
  if v_offer.payee_slug <> v_d.destination_ref then
    raise exception 'this disbursement pays %, not %', v_d.destination_ref, v_offer.payee_slug
      using errcode = '22023';
  end if;

  v_key := chipin.item_payee_key(v_d.item_id);
  if v_offer.resource_key <> v_key then
    raise exception 'this item buys %, not %', v_key, v_offer.resource_key
      using errcode = '22023';
  end if;

  if not exists (
    select 1 from public.item_payees ip
    where ip.item_id = v_d.item_id and ip.payee_slug = v_offer.payee_slug
  ) then
    raise exception 'payee % is not in this bucket frozen set', v_offer.payee_slug
      using errcode = '22023';
  end if;

  -- the price is the offer's, never the caller's. a worker that miscalculates
  -- cannot move money it did not have.
  v_cost := chipin.offer_cost_minor(
    v_offer.unit_price_minor, v_offer.unit_scale, v_offer.fee_bps,
    v_offer.fee_min_minor, p_delivered_scaled
  );

  if v_cost > v_d.amount_minor then
    raise exception 'this purchase costs % but only % was set aside',
      v_cost, v_d.amount_minor using errcode = '22023';
  end if;

  v_left := v_d.amount_minor - v_cost;

  insert into chipin.purchases (
    disbursement_id, item_id, payee_slug, offer_id, cost_minor,
    delivered_scaled, unit_label, unit_scale, external_ref
  ) values (
    v_d.id, v_d.item_id, v_offer.payee_slug, v_offer.id, v_cost,
    p_delivered_scaled, v_offer.unit_label, v_offer.unit_scale,
    nullif(btrim(coalesce(p_external_ref, '')), '')
  )
  returning * into v_row;

  -- what was spent leaves for clearing
  perform chipin.post_ledger(
    'payout'::public.chipin_ledger_txn_kind,
    null::uuid,
    v_d.project_id,
    v_d.currency,
    'purchase ' || v_row.id::text || ' at ' || v_offer.payee_slug,
    'item:' || v_d.item_id::text || ':disbursed_pending',
    'platform:clearing',
    v_cost
  );

  -- and what was not spent goes back to the item it was raised for. this is the
  -- leg that makes a $30 request against a $21.10 purchase honest instead of
  -- silently pocketing the change.
  if v_left > 0 then
    perform chipin.post_ledger(
      'payout'::public.chipin_ledger_txn_kind,
      null::uuid,
      v_d.project_id,
      v_d.currency,
      'purchase ' || v_row.id::text || ' left over',
      'item:' || v_d.item_id::text || ':disbursed_pending',
      'item:' || v_d.item_id::text || ':escrow',
      v_left
    );
  end if;

  update chipin.disbursements
     set status = 'settled',
         settled_at = now(),
         failure_reason = null,
         claim_expires_at = null
   where id = v_d.id;

  perform chipin.emit_event(
    'disbursement.purchased', 'disbursement', v_d.id,
    jsonb_build_object(
      'item_id', v_d.item_id,
      'project_id', v_d.project_id,
      'purchase_id', v_row.id,
      'payee_slug', v_offer.payee_slug,
      'cost_minor', v_cost,
      'leftover_minor', v_left,
      'currency', v_d.currency,
      'delivered_scaled', p_delivered_scaled,
      'unit_label', v_offer.unit_label
    )
  );

  return v_row;
end;
$$;

revoke all on function public.record_purchase(uuid, uuid, bigint, text) from public;
grant execute on function public.record_purchase(uuid, uuid, bigint, text) to service_role;

-- a worker that could not buy releases its claim instead of failing the
-- request. the money stays on the item, and the next pass can try again.
create or replace function public.release_disbursement(
  p_disbursement_id uuid,
  p_reason          text default null
) returns chipin.disbursements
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
    raise exception 'only a requested disbursement can be released (current: %)', v_row.status
      using errcode = '22023';
  end if;

  update chipin.disbursements
     set claim_expires_at = null,
         claimed_by = null,
         claimed_at = null,
         last_error = nullif(btrim(coalesce(p_reason, '')), '')
   where id = v_row.id
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function public.release_disbursement(uuid, text) from public;
grant execute on function public.release_disbursement(uuid, text) to service_role;

-- ----------------------------------------------------------------------------
-- the queue a worker reads
-- ----------------------------------------------------------------------------
create or replace view public.v_disbursement_queue as
select
  d.id                as disbursement_id,
  d.item_id,
  d.project_id,
  d.destination_kind,
  d.destination_ref,
  d.amount_minor,
  d.currency,
  d.attempts,
  d.claimed_by,
  d.claim_expires_at,
  d.claim_expires_at is not null and d.claim_expires_at >= now() as leased,
  d.attempts >= 3     as exhausted,
  d.last_error,
  p.ok                as plan_ok,
  p.reason            as plan_reason,
  p.payee_slug        as plan_payee_slug,
  p.cost_minor        as plan_cost_minor,
  p.delivered_scaled  as plan_delivered_scaled,
  p.unit_label        as plan_unit_label
from chipin.disbursements d
left join lateral (
  select * from chipin.plan_disbursement(d.id)
) p on true
where d.status = 'requested';

comment on view public.v_disbursement_queue is
  'Requested disbursements, their lease state, and what each would buy today. Exhausted rows need a human, not another retry.';

alter table chipin.purchases enable row level security;

drop policy if exists purchases_select_own on chipin.purchases;
create policy purchases_select_own on chipin.purchases
  for select using (
    exists (
      select 1
      from public.resource_items i
      join public.projects pr on pr.id = i.project_id
      where i.id = purchases.item_id
        and pr.owner_id = auth.uid()
    )
  );

revoke insert, update, delete on chipin.purchases from anon, authenticated;
grant select on public.v_disbursement_queue to anon, authenticated;
