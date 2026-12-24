-- ============================================================================
-- chipin.build :: 0027 :: domains, five registrars and a tld-scoped price
-- ----------------------------------------------------------------------------
-- a domain renewal is the cleanest bucket in the catalogue and the one most
-- likely to be modelled wrongly, so it is worth being explicit about why it is
-- shaped the way it is.
--
-- **a domain lives at exactly one registrar.** not "usually". the renewal is
-- charged by whoever holds the registration, so the payee is not a preference,
-- it is a fact about the domain. that makes a domain bucket provider-bound with
-- a set of one, and it is why the five registrars below are a list of choices
-- at listing time rather than a set to shop across at fulfilment. picking the
-- cheapest of five would buy a renewal at a registrar that does not hold the
-- domain, which is not a cheaper renewal, it is nothing.
--
-- **a renewal price depends on the tld.** .com at porkbun and .io at porkbun are
-- different products with different prices, so the resource is tld-scoped:
-- `domain_com`, `domain_dev`, `domain_io`. a bucket that named a bare `domain`
-- would have to price every tld the same, which is a lie that shows up as a
-- shortfall at renewal time.
--
-- **one unit is one year, and half a year is not a thing.** unit_scale is 1 for
-- a domain bucket, so partial funding lands on the bucket but the purchase is
-- whole years. this is the same rule 0008 applies to other presets, stated
-- where it is obvious rather than where it is not.
--
-- the prices are observations with a date and a source, exactly like the
-- provider presets in 0025. they move, sometimes twice a year, and a stale row
-- is a real risk: re-check before launch.
-- ============================================================================
\set ON_ERROR_STOP on

-- ----------------------------------------------------------------------------
-- 1. a registrar is a kind of payee, not a cloud that happens to sell domains
-- ----------------------------------------------------------------------------
alter type public.chipin_payee_kind add value if not exists 'registrar';

-- a domain bucket is a kind of gift, not infrastructure that happens to be
-- annual. naming it makes the route pairing below readable and lets the guards
-- speak about domains rather than about a resource key prefix.
alter type public.chipin_gift_kind add value if not exists 'domain';

-- the route is derived, so the derivation has to learn the new kind. this is
-- generated from the live definition rather than retyped, because retyping is
-- how 0023 nearly lost the 0013 abuse limits and how the savings branch above
-- nearly went missing from the constraint.
CREATE OR REPLACE FUNCTION chipin.guard_item_purpose_kind()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  v_category public.chipin_preset_category;
begin
  if new.gift_kind is null and new.provider_preset_id is not null then
    select p.category into v_category
    from public.provider_presets p
    where p.id = new.provider_preset_id;

    new.gift_kind := case v_category
      when 'compute'  then 'compute'
      when 'api'      then 'api_credits'
      when 'saas'     then 'subscription'
      when 'database' then 'infrastructure'
      when 'storage'  then 'infrastructure'
      when 'network'  then 'infrastructure'
      else null
    end;
  end if;

  if new.gift_kind is null then
    new.gift_kind := 'infrastructure';
  end if;

  if new.gift_kind = 'savings' then
    new.disbursement_route := 'external';

    if new.external_url is null then
      raise exception 'a savings bucket needs its destination: set external_url to the plan provider gifting link'
        using errcode = '23514';
    end if;

  elsif new.gift_kind in ('api_credits', 'compute', 'subscription', 'infrastructure', 'domain') then
    new.disbursement_route := 'vendor_direct';

  else
    if new.disbursement_route is null
       or new.disbursement_route not in ('reimbursement', 'refund_only') then
      new.disbursement_route := 'reimbursement';
    end if;
  end if;

  return new;
end;
$function$;

alter table public.resource_items
  drop constraint if exists resource_items_route_matches_kind;

alter table public.resource_items
  add constraint resource_items_route_matches_kind check (
    (gift_kind in ('api_credits', 'compute', 'subscription', 'infrastructure', 'domain')
       and disbursement_route = 'vendor_direct')
    or
    (gift_kind = 'savings'
       and disbursement_route = 'external'
       and external_url is not null)
    or
    (gift_kind in ('object', 'experience')
       and disbursement_route in ('reimbursement', 'refund_only'))
  );

-- ----------------------------------------------------------------------------
-- 2. the five registrars
-- ----------------------------------------------------------------------------
-- slugs are lowercase and hyphenated because a slug is an identifier, not a
-- brand: name.com is `name-com` here and reads as name.com everywhere a person
-- looks, which is display_name's job.
insert into public.payees (slug, display_name, payee_kind, homepage_url, notes)
values
  ('porkbun',   'Porkbun',   'registrar', 'https://porkbun.com',
   'Sells most domains at cost, so its renewal price tracks the registry fee.'),
  ('spaceship', 'Spaceship', 'registrar', 'https://www.spaceship.com',
   'Namecheap sibling brand. Cheapest of the five on .com renewals.'),
  ('namecheap', 'Namecheap', 'registrar', 'https://www.namecheap.com',
   'Priced above its own sibling brand on renewals.'),
  ('name-com',  'Name.com',  'registrar', 'https://www.name.com',
   'Regular renewal price, before coupons.'),
  ('godaddy',   'GoDaddy',   'registrar', 'https://www.godaddy.com',
   'Dearest of the five on renewals, and the one most likely to be already held.')
on conflict (slug) do nothing;

-- ----------------------------------------------------------------------------
-- 3. renewal prices, tld-scoped
-- ----------------------------------------------------------------------------
-- .com only, because .com is the one tld where all five could be checked
-- against a published price. a tld with no row here cannot be listed: the
-- item_payees guard already refuses a payee with no offer for the resource, so
-- the absence is enforced rather than remembered.
insert into public.payee_offers
  (payee_slug, resource_key, unit_label, unit_scale, unit_price_minor,
   min_purchase_minor, fee_bps, fee_min_minor, source_url)
select v.payee_slug, 'domain_com', 'domain year', 1, v.unit_price_minor,
       0::bigint, 0, 0::bigint, v.source_url
from (values
  ('spaceship', 998::bigint,  'https://www.spaceship.com/domains/'),
  ('porkbun',   1181::bigint, 'https://porkbun.com/tld/com'),
  ('namecheap', 1698::bigint, 'https://www.namecheap.com/domains/'),
  ('name-com',  1999::bigint, 'https://www.name.com/domains'),
  ('godaddy',   2199::bigint, 'https://www.godaddy.com/domains')
) as v(payee_slug, unit_price_minor, source_url)
where not exists (
  select 1 from public.payee_offers o
  where o.payee_slug = v.payee_slug
    and o.resource_key = 'domain_com'
);

comment on column public.payee_offers.resource_key is
  'What is bought, independent of who sells it. A domain renewal is tld-scoped: domain_com, domain_dev.';

-- ----------------------------------------------------------------------------
-- 4. the shape of a domain bucket
-- ----------------------------------------------------------------------------
create or replace function chipin.guard_domain_bucket()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.gift_kind = 'domain' then
    -- the domain is held at one registrar, so there is nothing to shop across.
    -- a category-bound domain bucket would promise a renewal at whichever
    -- registrar won the quote, and the registrar that wins cannot renew a
    -- domain it does not hold.
    if new.binding_scope <> 'provider' then
      raise exception 'a domain bucket names one registrar, so it is provider-bound (item %)', new.id
        using errcode = '23514';
    end if;

    if new.resource_key is null or new.resource_key !~ '^domain_[a-z]{2,}$' then
      raise exception 'a domain bucket buys a tld-scoped renewal, so its resource is domain_<tld> (got %)',
        coalesce(new.resource_key, 'null')
        using errcode = '23514';
    end if;

    -- a year is the smallest thing a registrar sells, and a partial one is not
    -- purchasable, so the bucket counts whole years
    if new.unit_scale <> 1 then
      raise exception 'a domain year does not divide, so unit_scale is 1 (got %)', new.unit_scale
        using errcode = '23514';
    end if;
  elsif new.resource_key ~ '^domain_[a-z]{2,}$' then
    raise exception 'a domain renewal resource belongs to a domain bucket, not to %', new.gift_kind
      using errcode = '23514';
  end if;

  return new;
end;
$$;

drop trigger if exists resource_items_domain_shape on public.resource_items;
create trigger resource_items_domain_shape
  before insert or update on public.resource_items
  for each row execute function chipin.guard_domain_bucket();

-- ----------------------------------------------------------------------------
-- 5. a domain bucket may only be paid at a registrar
-- ----------------------------------------------------------------------------
-- regenerated from the live 0025 body with one addition. the offer guard below
-- already stops a payee that cannot sell the resource, but it stops it by
-- accident of the offer table; this says the thing we mean.
create or replace function chipin.guard_item_payee()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_item_id uuid;
  v_key     text;
  v_binding public.chipin_purchase_binding;
  v_gift    public.chipin_gift_kind;
  v_count   integer;
  v_kind    public.chipin_payee_kind;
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

  select i.binding_scope, i.gift_kind into v_binding, v_gift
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

-- ----------------------------------------------------------------------------
-- 6. a domain bucket with no registrar cannot be backed
-- ----------------------------------------------------------------------------
-- 0025 refused a category bucket with no payee. a domain bucket is the same
-- problem for a different reason: there is no "later" at which the registrar
-- becomes known, because it is known when the domain is registered.
create or replace function chipin.guard_contribution_has_payee()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_binding public.chipin_purchase_binding;
  v_gift    public.chipin_gift_kind;
begin
  select i.binding_scope, i.gift_kind into v_binding, v_gift
  from public.resource_items i
  where i.id = new.item_id;

  if (v_binding = 'category' or v_gift = 'domain') and not exists (
    select 1 from public.item_payees ip where ip.item_id = new.item_id
  ) then
    raise exception 'this bucket has no payee yet, so there is nowhere for the money to land (item %)', new.item_id
      using errcode = '23514';
  end if;

  return new;
end;
$$;

-- ----------------------------------------------------------------------------
-- 7. the list a builder picks from
-- ----------------------------------------------------------------------------
-- the five registrars are options, so the options are queryable. newest offer
-- per registrar and tld, because a price change is a new row.
-- distinct on has to order by its own keys first, so the price order a person
-- actually wants is applied outside it
create or replace view public.v_domain_payees as
select *
from (
  select distinct on (o.resource_key, o.payee_slug)
    o.resource_key,
    split_part(o.resource_key, '_', 2) as tld,
    o.payee_slug,
    p.display_name,
    p.homepage_url,
    o.unit_price_minor                 as renewal_price_minor,
    o.source_url,
    o.captured_at
  from public.payee_offers o
  join public.payees p on p.slug = o.payee_slug
  where p.payee_kind = 'registrar'
    and o.resource_key ~ '^domain_[a-z]{2,}$'
  order by o.resource_key, o.payee_slug, o.captured_at desc, o.id desc
) q
order by q.resource_key, q.renewal_price_minor, q.payee_slug;

comment on view public.v_domain_payees is
  'The registrars a domain bucket can name, with the renewal price each published when it was last captured.';

grant select on public.v_domain_payees to anon, authenticated;
