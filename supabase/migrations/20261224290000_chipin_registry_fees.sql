-- ============================================================================
-- chipin.build :: 0029 :: the charge is the all-in number
-- ----------------------------------------------------------------------------
-- 0028 made a bucket reserve more than the merchant charges, so tax cannot leave
-- it short. that was half the job. the other half is that the number we were
-- reserving against was not the charge.
--
-- a .com renewal is not one number. the registrar bills its own price, and then
-- a registry fee on top of it, which for .com is icann's 0.20 per domain year.
-- whois privacy is a third line at the registrars that sell it. 0027 seeded the
-- advertised renewal price and called it the charge, so at a registrar that adds
-- the fee at checkout the charge was 20 cents light before tax ever applied. a
-- percentage allowance covers that by luck, and luck is not a model.
--
-- so an offer now carries `flat_fee_minor`: the mandatory per-unit charges the
-- registrar bills separately, and `unit_charge_minor`, a generated column that
-- is the two added together. every reader of a price reads the generated
-- column, so the advertised price is not available to pass by accident:
--
--   unit_price_minor    what the registrar advertises
--   flat_fee_minor      the registry fee it adds at checkout, per unit
--   unit_charge_minor   what the card is actually charged, before tax
--   reserve_minor       the charge plus the 0028 allowance
--
-- the distinction from 0028 matters and is the reason this is not just a bigger
-- allowance. tax is unknowable at listing time, so it is a margin that returns
-- when it is not charged. a registry fee is knowable, so it is part of the
-- charge, it is what the ledger records as spent, and it is visible in the
-- option a builder picks from. an allowance for a known cost is a way of not
-- knowing something we do know.
--
-- seeded from the registrars' own pages, which disagree about whether the fee is
-- inside the advertised number:
--
--   porkbun    11.81 + 0.00   "all prices include icann and any other fees"
--   spaceship   9.98 + 0.20   "plus any applicable icann fee"
--   namecheap  16.98 + 0.20   icann fee described as charged annually
--   name.com   19.99 + 0.20   not verified either way, so it is assumed charged
--   godaddy    21.99 + 0.20   not verified either way, so it is assumed charged
--
-- assuming a fee that is in fact included over-reserves 20 cents, and the 0028
-- leftover leg returns it. assuming it is included when it is not under-reserves
-- and refuses the purchase. the first error is free and the second is not, so
-- unverified registrars are seeded as charging.
--
-- whois privacy is 0 at all five today: porkbun free forever and never sold as
-- an add-on, namecheap whoisguard free for life, and the other three include it.
-- it is not a separate column because it is not a separate kind of thing: when a
-- registrar charges for privacy it is a mandatory per-unit charge and it goes in
-- flat_fee_minor, next to the registry fee.
-- ============================================================================
\set ON_ERROR_STOP on

-- ----------------------------------------------------------------------------
-- 1. the registry fee is data, and the charge is derived from it
-- ----------------------------------------------------------------------------
alter table public.payee_offers
  add column if not exists flat_fee_minor bigint not null default 0;

alter table public.payee_offers
  drop constraint if exists payee_offers_flat_fee_valid;

alter table public.payee_offers
  add constraint payee_offers_flat_fee_valid check (flat_fee_minor between 0 and 100000);

comment on column public.payee_offers.flat_fee_minor is
  'Mandatory per-unit charges the registrar bills separately from its advertised price: the registry fee, and whois privacy where it is sold. Not tax, which is the allowance.';

alter table public.payee_offers
  add column if not exists unit_charge_minor bigint
  generated always as (unit_price_minor + flat_fee_minor) stored;

comment on column public.payee_offers.unit_charge_minor is
  'What the card is charged per unit before tax. Every reader of a price uses this, never unit_price_minor, so the advertised price cannot be mistaken for the charge.';

-- the registry fee is the same 0.20 at every registrar, because it is icann's
-- and not theirs. porkbun stays at zero: their pricing page says the advertised
-- number already includes it, which is a claim only they make.
update public.payee_offers
   set flat_fee_minor = 20
 where resource_key ~ '^domain_[a-z]{2,}$'
   and flat_fee_minor = 0
   and payee_slug <> 'porkbun';

-- ----------------------------------------------------------------------------
-- 2. the three readers move to the charge
-- ----------------------------------------------------------------------------
-- regenerated from the live definitions rather than retyped, for the reason
-- 0027 and 0028 already learned.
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
             e.unit_charge_minor, e.unit_scale, e.fee_bps, e.fee_min_minor,
             e.tax_bps, e.min_purchase_minor, v_budget
           ) as delivered_scaled,
           e.unit_charge_minor as unit_price_minor,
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

CREATE OR REPLACE FUNCTION public.record_purchase(p_disbursement_id uuid, p_offer_id uuid, p_delivered_scaled bigint, p_external_ref text DEFAULT NULL::text)
 RETURNS chipin.purchases
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    v_offer.unit_charge_minor, v_offer.unit_scale, v_offer.fee_bps,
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
$function$;


-- ----------------------------------------------------------------------------
-- 3. the option shows all four numbers
-- ----------------------------------------------------------------------------
-- a builder needs the advertised price to recognise the registrar, the registry
-- fee to see what it is not, the charge to know what will be spent, and the
-- reserve to know what to ask for. showing only the first is how a bucket gets
-- priced at the advertised number and then cannot buy the thing.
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
    o.unit_price_minor as advertised_price_minor,
    o.flat_fee_minor as registry_fee_minor,
    chipin.offer_cost_minor(
      o.unit_charge_minor, o.unit_scale, o.fee_bps, o.fee_min_minor, o.unit_scale
    ) as renewal_price_minor,
    chipin.offer_reserve_minor(
      o.unit_charge_minor, o.unit_scale, o.fee_bps, o.fee_min_minor,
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
  'The registrars a domain bucket can name: the advertised price, the registry fee it excludes, the all-in charge, and what a bucket must hold to buy one.';

grant select on public.v_domain_payees to anon, authenticated;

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
             o.unit_charge_minor, o.unit_scale, o.fee_bps, o.fee_min_minor,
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
