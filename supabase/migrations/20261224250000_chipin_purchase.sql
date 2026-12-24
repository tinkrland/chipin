-- ============================================================================
-- chipin.build :: 0025 :: payee sets, binding scope, purchase quote
-- ----------------------------------------------------------------------------
-- 0024 made the money land on an item. this one decides WHICH PLACE the item
-- can be bought from, and how much a given amount of money actually buys.
--
-- the brief here is the two tiers the owner settled on:
--
--   provider-bound  "20 claude credits"      one payee: the lab. the promise
--                                             names the product, so the unit
--                                             may be the vendor's own unit.
--   category-bound  "$30 of inference"       a named SET of payees, all of
--                                             which sell the same resource.
--                                             the promise is capacity, not a
--                                             model, so the unit must be money.
--
-- the rule that keeps this honest: a category-bound bucket cannot name a
-- vendor unit, because the exact model is not bound. enforced as
-- unit_price_minor = unit_scale, which is the arithmetic form of "one unit of
-- quantity costs one minor unit", i.e. the quantity IS money. a label alone
-- would be copy, and copy cannot be enforced.
--
-- the second rule: the payee set is a SET, not a choice at fulfilment time
-- from anything convenient. it is frozen once someone backs the item, exactly
-- like disbursement_route in 0019, so the destination a backer saw is the
-- destination that gets paid. the winner inside the set is decided by
-- purchase_quote() from recorded offers, and the merchant-locked card is
-- issued then, when the merchant is finally known.
-- ============================================================================
\set ON_ERROR_STOP on

do $$ begin
  create type public.chipin_purchase_binding as enum ('provider', 'category');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.chipin_payee_kind as enum ('lab', 'aggregator', 'cloud');
exception when duplicate_object then null; end $$;

-- ----------------------------------------------------------------------------
-- the item declares how tightly it is bound
-- ----------------------------------------------------------------------------
alter table public.resource_items
  add column if not exists binding_scope public.chipin_purchase_binding
    not null default 'provider',
  add column if not exists resource_key text;

alter table public.resource_items
  drop constraint if exists resource_items_binding_scope_valid;

alter table public.resource_items
  add constraint resource_items_binding_scope_valid check (
    case binding_scope
      when 'provider' then
        -- a provider-bound bucket names one vendor, so any resource key is
        -- only a description of what that vendor sells
        true
      when 'category' then
        -- a category bucket promises fungible capacity, which only these two
        -- kinds have: a subscription month belongs to one vendor, a registrar
        -- renewal belongs to one registrar, and a 529 is an external rail
        gift_kind in ('api_credits', 'compute')
        and resource_key is not null
        and unit_price_minor = unit_scale
    end
  );

alter table public.resource_items
  drop constraint if exists resource_items_resource_key_shape;

alter table public.resource_items
  add constraint resource_items_resource_key_shape check (
    resource_key is null
    or resource_key ~ '^[a-z0-9][a-z0-9_-]{0,39}$'
  );

comment on column public.resource_items.binding_scope is
  'provider: one payee, the product is named. category: a set of payees selling the same resource, the unit is money.';
comment on column public.resource_items.resource_key is
  'What is being bought, independent of who sells it (h100, mi300x, inference_credits). Required for category binding.';

-- ----------------------------------------------------------------------------
-- the purpose guard now freezes the binding too. replacing the function from
-- 0021 verbatim plus the two new fields, so nothing shipped earlier is lost.
-- ----------------------------------------------------------------------------
create or replace function chipin.guard_item_purpose_frozen()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if (new.gift_kind is distinct from old.gift_kind
      or new.disbursement_route is distinct from old.disbursement_route
      or new.vendor_name is distinct from old.vendor_name
      or new.external_url is distinct from old.external_url
      or new.provider_preset_id is distinct from old.provider_preset_id
      or new.binding_scope is distinct from old.binding_scope
      or new.resource_key is distinct from old.resource_key)
     and exists (
       select 1 from public.contributions c
       where c.item_id = old.id
         and c.status in ('pending', 'paid')
     )
  then
    raise exception 'where an item money can go is frozen once it has backers (item %)', old.id
      using errcode = '23514';
  end if;

  return new;
end;
$$;

-- ----------------------------------------------------------------------------
-- payees: who can be paid, and what they sell at what price
-- ----------------------------------------------------------------------------
create table if not exists public.payees (
  slug          text primary key,
  display_name  text not null,
  payee_kind    public.chipin_payee_kind not null,
  homepage_url  text,
  notes         text,
  created_at    timestamptz not null default now(),

  constraint payees_slug_shape
    check (slug ~ '^[a-z0-9][a-z0-9-]{1,39}$'),
  constraint payees_name_len
    check (char_length(display_name) between 1 and 80),
  constraint payees_url_https
    check (homepage_url is null or homepage_url ~ '^https://')
);

comment on table public.payees is
  'Who chipin can pay for a bucket. A lab sells its own product; an aggregator or cloud resells many.';

-- offers are append-only price observations, not a price feed. the newest row
-- per (payee, resource) is the one purchase_quote() uses, so a price change is
-- a new row with a new captured_at rather than an update that rewrites history.
create table if not exists public.payee_offers (
  id                 uuid primary key default gen_random_uuid(),
  payee_slug         text not null references public.payees (slug) on delete cascade,
  resource_key       text not null,
  unit_label         text not null,
  unit_scale         integer not null,
  unit_price_minor   bigint not null,
  min_purchase_minor bigint not null default 0,
  fee_bps            integer not null default 0,
  fee_min_minor      bigint not null default 0,
  captured_at        timestamptz not null default now(),
  source_url         text,

  constraint payee_offers_resource_shape
    check (resource_key ~ '^[a-z0-9][a-z0-9_-]{0,39}$'),
  constraint payee_offers_unit_label_len
    check (char_length(unit_label) between 1 and 40),
  constraint payee_offers_scale_valid
    check (unit_scale in (1, 10, 100, 1000, 10000)),
  constraint payee_offers_price_valid
    check (unit_price_minor > 0 and unit_price_minor <= 1000000000),
  constraint payee_offers_min_valid
    check (min_purchase_minor >= 0),
  constraint payee_offers_fee_valid
    check (fee_bps between 0 and 5000 and fee_min_minor >= 0),
  constraint payee_offers_source_https
    check (source_url is null or source_url ~ '^https://')
);

comment on column public.payee_offers.fee_bps is
  'The payee card surcharge on a top-up, in basis points. openrouter charges 550 (5.5%) with an 80 cent floor, which is why the fee lives here and not in copy.';
comment on column public.payee_offers.min_purchase_minor is
  'Smallest top-up this payee accepts. An offer below this is skipped, not rounded up.';

create index if not exists payee_offers_lookup
  on public.payee_offers (payee_slug, resource_key, captured_at desc);

-- ----------------------------------------------------------------------------
-- the frozen set of payees for one item
-- ----------------------------------------------------------------------------
create table if not exists public.item_payees (
  item_id     uuid not null references public.resource_items (id) on delete cascade,
  payee_slug  text not null references public.payees (slug) on delete restrict,
  created_at  timestamptz not null default now(),

  primary key (item_id, payee_slug)
);

comment on table public.item_payees is
  'The destinations a bucket may be paid at. A set for category binding, exactly one row for provider binding, frozen once backed.';

create or replace function chipin.item_payee_key(p_item_id uuid)
returns text
language sql
stable
set search_path = ''
as $$
  -- what the payee has to be able to sell. a category bucket names a fungible
  -- resource; a provider bucket may name one too, but falls back to the unit
  -- label so "a month of supabase" matches supabase's own offer.
  select coalesce(i.resource_key, i.unit_label)
  from public.resource_items i
  where i.id = p_item_id;
$$;

create or replace function chipin.guard_item_payee()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_item_id  uuid := coalesce(new.item_id, old.item_id);
  v_key      text;
  v_binding  public.chipin_purchase_binding;
  v_count    integer;
begin
  if exists (
    select 1 from public.contributions c
    where c.item_id = v_item_id
      and c.status in ('pending', 'paid')
  ) then
    raise exception 'the payees for an item are frozen once it has backers (item %)', v_item_id
      using errcode = '23514';
  end if;

  select i.binding_scope into v_binding
  from public.resource_items i
  where i.id = v_item_id;

  if tg_op = 'DELETE' then
    return old;
  end if;

  -- a payee that cannot sell this thing is not a destination, it is a hope
  v_key := chipin.item_payee_key(v_item_id);

  if v_key is not null and not exists (
    select 1 from public.payee_offers o
    where o.payee_slug = new.payee_slug
      and o.resource_key = v_key
  ) then
    raise exception 'payee % has no offer for % (item %)', new.payee_slug, v_key, v_item_id
      using errcode = '23514';
  end if;

  -- provider binding names the product, so it names exactly one place to buy it
  if v_binding = 'provider' then
    select count(*) into v_count
    from public.item_payees ip
    where ip.item_id = v_item_id
      and ip.payee_slug <> new.payee_slug;

    if v_count > 0 then
      raise exception 'a provider-bound bucket names exactly one payee (item %)', v_item_id
        using errcode = '23514';
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists item_payees_guard on public.item_payees;
create trigger item_payees_guard
  before insert or delete on public.item_payees
  for each row execute function chipin.guard_item_payee();

-- ----------------------------------------------------------------------------
-- a category bucket with nowhere to go cannot be backed. this is a trigger on
-- contributions rather than a rewrite of create_contribution, the same shape
-- 0021 used to refuse money for an external bucket.
-- ----------------------------------------------------------------------------
create or replace function chipin.guard_contribution_has_payee()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_binding public.chipin_purchase_binding;
begin
  select i.binding_scope into v_binding
  from public.resource_items i
  where i.id = new.item_id;

  if v_binding = 'category' and not exists (
    select 1 from public.item_payees ip where ip.item_id = new.item_id
  ) then
    raise exception 'this bucket has no payee yet, so there is nowhere for the money to land (item %)', new.item_id
      using errcode = '23514';
  end if;

  return new;
end;
$$;

drop trigger if exists contributions_need_payee on public.contributions;
create trigger contributions_need_payee
  before insert on public.contributions
  for each row execute function chipin.guard_contribution_has_payee();

-- ----------------------------------------------------------------------------
-- the arithmetic. both functions are pure integer, so a quote is reproducible
-- from the offer row and the budget alone.
-- ----------------------------------------------------------------------------
create or replace function chipin.offer_cost_minor(
  p_unit_price_minor bigint,
  p_unit_scale       integer,
  p_fee_bps          integer,
  p_fee_min_minor    bigint,
  p_qty_scaled       bigint
) returns bigint
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_whole bigint;
  v_rem   bigint;
  v_base  bigint;
  v_fee   bigint;
begin
  if p_qty_scaled <= 0 then
    return 0;
  end if;

  -- split before multiplying: qty * price overflows long before the answer does
  v_whole := p_qty_scaled / p_unit_scale;
  v_rem   := p_qty_scaled % p_unit_scale;
  v_base  := v_whole * p_unit_price_minor
             + ((v_rem * p_unit_price_minor) + p_unit_scale - 1) / p_unit_scale;

  v_fee := greatest(
    p_fee_min_minor,
    (v_base * p_fee_bps + 9999) / 10000
  );

  return v_base + v_fee;
end;
$$;

create or replace function chipin.offer_delivered_scaled(
  p_unit_price_minor bigint,
  p_unit_scale       integer,
  p_fee_bps          integer,
  p_fee_min_minor    bigint,
  p_min_purchase_minor bigint,
  p_budget_minor     bigint
) returns bigint
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_lo bigint := 0;
  v_hi bigint;
  v_mid bigint;
begin
  if p_budget_minor <= 0 or p_budget_minor < p_min_purchase_minor then
    return 0;
  end if;

  -- an upper bound with the fees ignored. cost() is monotone in qty, so a
  -- binary search lands exactly on the largest quantity the budget affords.
  v_hi := (p_budget_minor * p_unit_scale) / p_unit_price_minor;

  while v_lo < v_hi loop
    v_mid := (v_lo + v_hi + 1) / 2;
    if chipin.offer_cost_minor(
         p_unit_price_minor, p_unit_scale, p_fee_bps, p_fee_min_minor, v_mid
       ) <= p_budget_minor then
      v_lo := v_mid;
    else
      v_hi := v_mid - 1;
    end if;
  end loop;

  return v_lo;
end;
$$;

-- ----------------------------------------------------------------------------
-- the quote: given a budget (default: the item escrow), which payee in the
-- frozen set delivers the most, and what does it cost. cheapest wins on a tie,
-- then slug, so the answer never depends on row order.
-- ----------------------------------------------------------------------------
create or replace function chipin.purchase_quote(
  p_item_id      uuid,
  p_budget_minor bigint default null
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

-- ----------------------------------------------------------------------------
-- read surface for the shelf
-- ----------------------------------------------------------------------------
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

-- ----------------------------------------------------------------------------
-- seed: the payees the brief named, and the offers we could verify
-- ----------------------------------------------------------------------------
insert into public.payees (slug, display_name, payee_kind, homepage_url, notes)
values
  ('anthropic',           'Anthropic',              'lab',        'https://anthropic.com',      'Sells claude only, so a bucket paid here can promise the model.'),
  ('openai',              'OpenAI',                 'lab',        'https://openai.com',         'Sells its own models only.'),
  ('openrouter',          'OpenRouter',             'aggregator', 'https://openrouter.ai',      'One payee, 800+ models. Credits are fungible across models, so it cannot promise one.'),
  ('gmicloud',            'GMI Cloud',              'cloud',      'https://www.gmicloud.ai',    'Inference and GPU instances.'),
  ('nebius',              'Nebius AI Cloud',        'cloud',      'https://nebius.com',         'GPU instances, spot and on-demand.'),
  ('amd-developer-cloud', 'AMD Developer Cloud',    'cloud',      'https://www.amd.com/en/developer/resources/cloud-access/amd-developer-cloud.html',
                                                                   'Instinct MI300X only. Cannot satisfy an h100 bucket.')
on conflict (slug) do nothing;

-- prices are observations with a date and a source, not a feed. re-check them
-- before launch, exactly like the provider presets in 0008.
insert into public.payee_offers
  (payee_slug, resource_key, unit_label, unit_scale, unit_price_minor,
   min_purchase_minor, fee_bps, fee_min_minor, source_url)
select v.payee_slug, v.resource_key, v.unit_label, v.unit_scale, v.unit_price_minor,
       v.min_purchase_minor, v.fee_bps, v.fee_min_minor, v.source_url
from (values
  ('anthropic', 'claude_credit', 'USD of credit', 100, 100::bigint, 0::bigint, 0,   0::bigint, 'https://anthropic.com/pricing'),
  ('openai',    'openai_credit', 'USD of credit', 100, 100::bigint, 0::bigint, 0,   0::bigint, 'https://openai.com/api/pricing'),
  -- 5.5% with an 80 cent floor on card credit purchases, per their faq
  ('openrouter', 'inference_credits', 'USD of credit', 100, 100::bigint, 0::bigint, 550, 80::bigint, 'https://openrouter.ai/docs/faq'),
  ('gmicloud',  'h100',          'GPU hour',      1000, 260::bigint, 0::bigint, 0,   0::bigint, 'https://www.gmicloud.ai'),
  ('gmicloud',  'inference_credits', 'USD of credit', 100, 100::bigint, 0::bigint, 0, 0::bigint, 'https://www.gmicloud.ai/en/developers'),
  ('nebius',    'h100',          'GPU hour',      1000, 450::bigint, 0::bigint, 0,   0::bigint, 'https://docs.nebius.com/compute/resources/pricing'),
  ('amd-developer-cloud', 'mi300x', 'GPU hour',   1000, 199::bigint, 0::bigint, 0,   0::bigint, 'https://www.amd.com/en/developer/resources/cloud-access/amd-developer-cloud.html')
) as v(payee_slug, resource_key, unit_label, unit_scale, unit_price_minor,
       min_purchase_minor, fee_bps, fee_min_minor, source_url)
where not exists (
  select 1 from public.payee_offers o
  where o.payee_slug = v.payee_slug
    and o.resource_key = v.resource_key
);

-- ----------------------------------------------------------------------------
-- privileges
-- ----------------------------------------------------------------------------
alter table public.payees       enable row level security;
alter table public.payee_offers enable row level security;
alter table public.item_payees  enable row level security;

drop policy if exists payees_select_all on public.payees;
create policy payees_select_all on public.payees
  for select using (true);

drop policy if exists payee_offers_select_all on public.payee_offers;
create policy payee_offers_select_all on public.payee_offers
  for select using (true);

drop policy if exists item_payees_select_all on public.item_payees;
create policy item_payees_select_all on public.item_payees
  for select using (true);

revoke insert, update, delete on public.payees       from anon, authenticated;
revoke insert, update, delete on public.payee_offers from anon, authenticated;
revoke insert, update, delete on public.item_payees  from anon, authenticated;

grant select on public.payees       to anon, authenticated;
grant select on public.payee_offers to anon, authenticated;
grant select on public.item_payees  to anon, authenticated;
grant select on public.v_item_purchase to anon, authenticated;

revoke all on function chipin.purchase_quote(uuid, bigint) from public;
grant execute on function chipin.purchase_quote(uuid, bigint) to anon, authenticated;

-- ----------------------------------------------------------------------------
-- the builder's one call: replace the set atomically. ownership is checked
-- here because the table itself is service-role write.
-- ----------------------------------------------------------------------------
create or replace function public.set_item_payees(
  p_item_id uuid,
  p_payees  text[]
) returns text[]
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_slug  text;
  v_out   text[];
begin
  select p.owner_id into v_owner
  from public.resource_items i
  join public.projects p on p.id = i.project_id
  where i.id = p_item_id;

  if v_owner is null then
    raise exception 'no such item (%)', p_item_id using errcode = '22023';
  end if;

  if v_owner <> auth.uid()
     and coalesce(current_setting('request.jwt.claim.role', true), '') <> 'service_role' then
    raise exception 'only the project owner can choose where a bucket is paid'
      using errcode = '42501';
  end if;

  delete from public.item_payees where item_id = p_item_id;

  foreach v_slug in array coalesce(p_payees, array[]::text[]) loop
    insert into public.item_payees (item_id, payee_slug)
    values (p_item_id, v_slug);
  end loop;

  select array_agg(ip.payee_slug order by ip.payee_slug) into v_out
  from public.item_payees ip
  where ip.item_id = p_item_id;

  return v_out;
end;
$$;

revoke all on function public.set_item_payees(uuid, text[]) from public;
grant execute on function public.set_item_payees(uuid, text[]) to authenticated;
