-- ============================================================================
-- chipin.build :: 0028 :: an allowance, because a list price is not a budget
-- ----------------------------------------------------------------------------
-- 0027 priced a .com renewal at porkbun's list price, 1181, and a bucket priced
-- at 1181 is a bucket that cannot buy a renewal. the registrar charges the list
-- price plus whatever its tax rules add on top, and the card authorization has
-- to cover the whole charge. priced at exactly 1181, the purchase is refused for
-- a shortfall of a few percent and the owner has done nothing wrong.
--
-- the mistake is not the arithmetic, it is the assumption that the price we
-- captured is the price that will be charged. so an offer now carries a
-- `tax_bps` allowance, and two numbers come out of it:
--
--   cost_minor     what the merchant charges. the offer's price plus its fee.
--   reserve_minor  cost plus the allowance. what a bucket must hold to buy it.
--
-- **the allowance is reserved, never recorded as spent.** that distinction is
-- the whole design. if the allowance went into cost, record_purchase would
-- report money leaving for platform:clearing that the card never charged, and
-- the ledger would be wrong in the one direction nobody checks. instead the
-- purchase records the charge, the leftover returns to the item's escrow, and
-- the allowance that was not needed comes back to the bucket.
--
-- delivery is solved against the reserve, not the cost, so a quote never
-- promises a unit the money cannot cover after tax. the charge it reports is
-- still the charge, which is why a $13.00 bucket quoting one porkbun renewal
-- reports 1181 spent and 119 left over.
--
-- what the allowance is not: a tax rate. tax depends on the card's jurisdiction
-- and the merchant's registration, neither of which is known when a bucket is
-- listed. at a US registrar paid by a US-issued card it is usually zero, which
-- is why the allowance comes back rather than being spent. it is a margin for
-- the cases where it is not zero, and for the drift between the day a price was
-- captured and the day it is charged: .com renewal prices move annually, and
-- porkbun moved theirs on 1 november 2026.
-- ============================================================================
\set ON_ERROR_STOP on

-- ----------------------------------------------------------------------------
-- 1. the allowance is data, per offer
-- ----------------------------------------------------------------------------
alter table public.payee_offers
  add column if not exists tax_bps integer not null default 0;

alter table public.payee_offers
  drop constraint if exists payee_offers_tax_valid;

alter table public.payee_offers
  add constraint payee_offers_tax_valid check (tax_bps between 0 and 5000);

comment on column public.payee_offers.tax_bps is
  'An allowance on top of the merchant charge, reserved when a bucket is priced and never recorded as spent. Not a tax rate: the rate is unknown until the card is charged.';

-- the list price did not change, so this is a correction to a row rather than a
-- new price observation. ten percent covers a typical vat rate, and it returns
-- to the bucket when it is not charged.
update public.payee_offers
   set tax_bps = 1000
 where resource_key ~ '^domain_[a-z]{2,}$'
   and tax_bps = 0;

-- ----------------------------------------------------------------------------
-- 2. reserve is cost plus the allowance
-- ----------------------------------------------------------------------------
create or replace function chipin.offer_reserve_minor(
  p_unit_price_minor bigint,
  p_unit_scale       integer,
  p_fee_bps          integer,
  p_fee_min_minor    bigint,
  p_tax_bps          integer,
  p_qty_scaled       bigint
) returns bigint
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_cost bigint;
begin
  v_cost := chipin.offer_cost_minor(
    p_unit_price_minor, p_unit_scale, p_fee_bps, p_fee_min_minor, p_qty_scaled
  );

  if v_cost <= 0 then
    return 0;
  end if;

  return (v_cost * (10000 + p_tax_bps) + 9999) / 10000;
end;
$$;

comment on function chipin.offer_reserve_minor is
  'What a bucket must hold to buy a quantity: the merchant charge plus the allowance. Rounded up, because a reserve that rounds down is a reserve that falls short.';

-- ----------------------------------------------------------------------------
-- 3. delivery is solved against the reserve
-- ----------------------------------------------------------------------------
-- the arity changes, so the old one is dropped rather than left behind as an
-- overload that a future caller would silently bind to. the search upper bound
-- ignores both fee and allowance, which is still a valid ceiling: cost and
-- reserve are both monotone in quantity.
drop function if exists chipin.offer_delivered_scaled(bigint, integer, integer, bigint, bigint, bigint);

create or replace function chipin.offer_delivered_scaled(
  p_unit_price_minor   bigint,
  p_unit_scale         integer,
  p_fee_bps            integer,
  p_fee_min_minor      bigint,
  p_tax_bps            integer,
  p_min_purchase_minor bigint,
  p_budget_minor       bigint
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

  v_hi := (p_budget_minor * p_unit_scale) / p_unit_price_minor;

  while v_lo < v_hi loop
    v_mid := (v_lo + v_hi + 1) / 2;
    if chipin.offer_reserve_minor(
         p_unit_price_minor, p_unit_scale, p_fee_bps, p_fee_min_minor,
         p_tax_bps, v_mid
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
-- 4. the quote reads the allowance, and still reports the charge
-- ----------------------------------------------------------------------------
-- regenerated from the live 0026 definition rather than retyped, for the reason
-- 0027 already learned twice.
CREATE OR REPLACE FUNCTION chipin.purchase_quote(p_item_id uuid, p_budget_minor bigint DEFAULT NULL::bigint, p_payee_slug text DEFAULT NULL::text)
 RETURNS TABLE(offer_id uuid, payee_slug text, resource_key text, unit_label text, unit_scale integer, delivered_scaled bigint, cost_minor bigint)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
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
             e.tax_bps, e.min_purchase_minor, v_budget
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
$function$;

-- ----------------------------------------------------------------------------
-- 5. the options carry both numbers
-- ----------------------------------------------------------------------------
-- a builder needs the charge to know what the thing costs and the reserve to
-- know what to ask for. showing only the charge is how a bucket gets priced at
-- zero padding.
drop view if exists public.v_domain_payees;

create or replace view public.v_domain_payees as
select *
from (
  select distinct on (o.resource_key, o.payee_slug)
    o.resource_key,
    split_part(o.resource_key, '_', 2) as tld,
    o.payee_slug,
    p.display_name,
    p.homepage_url,
    chipin.offer_cost_minor(
      o.unit_price_minor, o.unit_scale, o.fee_bps, o.fee_min_minor, o.unit_scale
    ) as renewal_price_minor,
    chipin.offer_reserve_minor(
      o.unit_price_minor, o.unit_scale, o.fee_bps, o.fee_min_minor,
      o.tax_bps, o.unit_scale
    ) as funding_price_minor,
    o.tax_bps,
    o.source_url,
    o.captured_at
  from public.payee_offers o
  join public.payees p on p.slug = o.payee_slug
  where p.payee_kind = 'registrar'
    and o.resource_key ~ '^domain_[a-z]{2,}$'
  order by o.resource_key, o.payee_slug, o.captured_at desc, o.id desc
) q
order by q.resource_key, q.funding_price_minor, q.payee_slug;

comment on view public.v_domain_payees is
  'The registrars a domain bucket can name: what each charges for a year, and what a bucket must hold to buy one.';

grant select on public.v_domain_payees to anon, authenticated;

-- ----------------------------------------------------------------------------
-- 6. a bucket priced at the list price cannot buy the thing
-- ----------------------------------------------------------------------------
-- the general version of this question is purchase_quote's, and the answer is
-- reported at fulfilment as below_minimum. a domain bucket is the case where the
-- answer can be known at listing time and must be, because there is exactly one
-- payee and no cheaper alternative to fall back on.
CREATE OR REPLACE FUNCTION chipin.guard_item_payee()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  v_item_id uuid;
  v_key     text;
  v_binding public.chipin_purchase_binding;
  v_gift    public.chipin_gift_kind;
  v_count   integer;
  v_kind    public.chipin_payee_kind;
  v_unit_price bigint;
  v_label   text;
  v_reserve bigint;
begin
  v_item_id := case when tg_op = 'DELETE' then old.item_id else new.item_id end;

  -- frozen means frozen in both directions. 0025 froze the set this way and
  -- set_item_payees deletes before it inserts, so a removal has to be refused
  -- too or the freeze is only a freeze on additions.
  if exists (
    select 1 from public.contributions c
    where c.item_id = v_item_id
      and c.status in ('pending', 'paid')
  ) then
    raise exception 'the payees for an item are frozen once it has backers (item %)', v_item_id
      using errcode = '23514';
  end if;

  select i.binding_scope, i.gift_kind, i.unit_price_minor, i.unit_label
  into v_binding, v_gift, v_unit_price, v_label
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

  -- a renewal is charged by the registrar holding the domain, so a bucket paid
  -- at an aggregator is a bucket that cannot be fulfilled
  if v_gift = 'domain' then
    select p.payee_kind into v_kind from public.payees p where p.slug = new.payee_slug;

    if v_kind is distinct from 'registrar' then
      raise exception 'payee % is a %, not a registrar, so it cannot renew a domain (item %)',
        new.payee_slug, coalesce(v_kind::text, 'unknown'), v_item_id
        using errcode = '23514';
    end if;
  end if;

  -- a bucket priced at the list price cannot absorb the tax a registrar adds on
  -- top, so it would name a registrar and then buy nothing. the allowance is
  -- what makes the promise payable.
  if v_gift = 'domain' then
    select chipin.offer_reserve_minor(
             o.unit_price_minor, o.unit_scale, o.fee_bps, o.fee_min_minor,
             o.tax_bps, o.unit_scale
           )
    into v_reserve
    from public.payee_offers o
    where o.payee_slug = new.payee_slug
      and o.resource_key = v_key
    order by o.captured_at desc, o.id desc
    limit 1;

    if v_reserve is not null and v_unit_price < v_reserve then
      raise exception 'a % at % costs % with the allowance, so a bucket priced % would buy nothing (item %)',
        v_label, new.payee_slug, v_reserve, v_unit_price, v_item_id
        using errcode = '23514';
    end if;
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
$function$;
