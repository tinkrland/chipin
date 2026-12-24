-- ============================================================================
-- chipin.build :: 0030 :: two flat fees, because they have two reasons
-- ----------------------------------------------------------------------------
-- 0029 gave an offer one `flat_fee_minor` for "mandatory per-unit charges the
-- registrar bills separately: the registry fee, and whois privacy where it is
-- sold". gen.xyz is the registrar that shows why that is one column too few.
--
--   .xyz        15.00 a year, including icann fees
--   whois       1.00 a year, optional, sold as an add-on
--
-- so at gen.xyz the registry fee is zero and the privacy fee is a dollar. folded
-- into one column the row would report a dollar of icann fee that icann does not
-- charge, and the option a builder reads would say the wrong thing about where
-- the money goes.
--
-- the two are not the same kind of charge, which is the reason to separate them
-- rather than a reason to add them up carefully:
--
--   the registry fee is icann's, unavoidable, and the same 20 cents at every
--   registrar, because no registrar sets it
--
--   the privacy fee is the registrar's own product, optional at checkout, and it
--   varies: free at all five .com registrars and a dollar at gen.xyz
--
-- we buy privacy anyway, and that is a policy rather than a rule of the domain
-- business. a gifted domain whose whois record is public carries the details of
-- whoever registered it, which on a gift registry is the host, on a page that
-- strangers read. so the fee is in the charge, it is what the ledger records as
-- spent, and it is visible in the option. if that policy ever changes, the
-- column says where the dollar came from and a test says what happens when it
-- goes away.
--
-- so `flat_fee_minor` becomes `registry_fee_minor`, which is what it always
-- meant, and `privacy_fee_minor` sits beside it. the charge is the three
-- together, still generated, still the only thing a reader of a price touches.
-- ============================================================================
\set ON_ERROR_STOP on

-- the view reads the charge column, so it comes off before the column does
drop view if exists public.v_domain_payees;

-- ----------------------------------------------------------------------------
-- 1. the name says which fee it is, and privacy is its own
-- ----------------------------------------------------------------------------
alter table public.payee_offers
  rename column flat_fee_minor to registry_fee_minor;

comment on column public.payee_offers.registry_fee_minor is
  'The registry fee the registrar bills separately, per unit. ICANN''s 20 cents for a gTLD, identical at every registrar because no registrar sets it. Not tax, which is the allowance, and not privacy, which is the registrar''s own product.';

alter table public.payee_offers
  add column if not exists privacy_fee_minor bigint not null default 0;

alter table public.payee_offers
  drop constraint if exists payee_offers_privacy_fee_valid;

alter table public.payee_offers
  add constraint payee_offers_privacy_fee_valid check (privacy_fee_minor between 0 and 100000);

comment on column public.payee_offers.privacy_fee_minor is
  'What the registrar charges per unit for whois privacy. Optional at checkout and free at most registrars; chipin buys it regardless, because a public whois record on a gifted domain publishes the host''s details.';

-- a generated column cannot have its expression altered, so it is rebuilt. the
-- value is derived, so nothing is lost by dropping it.
alter table public.payee_offers
  drop column if exists unit_charge_minor;

alter table public.payee_offers
  add column unit_charge_minor bigint
  generated always as (unit_price_minor + registry_fee_minor + privacy_fee_minor) stored;

comment on column public.payee_offers.unit_charge_minor is
  'What the card is charged per unit before tax: the advertised price, the registry fee and whois privacy. Every reader of a price uses this, never unit_price_minor, so the advertised price cannot be mistaken for the charge.';

-- ----------------------------------------------------------------------------
-- 2. gen.xyz, the registrar that sells privacy
-- ----------------------------------------------------------------------------
insert into public.payees (slug, display_name, homepage_url, payee_kind)
values ('gen-xyz', 'gen.xyz', 'https://gen.xyz', 'registrar')
on conflict (slug) do nothing;

-- 15.00 a year including icann fees, plus 1.00 for privacy. standard .xyz, not
-- the 1.111b class, which is 99 cents for six to nine digit numeric names and is
-- a different product rather than a cheaper one.
insert into public.payee_offers (
  payee_slug, resource_key, unit_label, unit_scale, unit_price_minor,
  registry_fee_minor, privacy_fee_minor, min_purchase_minor,
  source_url, captured_at, tax_bps
) values (
  'gen-xyz', 'domain_xyz', 'domain year', 1, 1500,
  0, 100, 0,
  'https://gen.xyz/pricing', now(), 1000
);

-- ----------------------------------------------------------------------------
-- 3. the option shows each fee, and the charge
-- ----------------------------------------------------------------------------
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
    o.registry_fee_minor,
    o.privacy_fee_minor,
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
  'The registrars a bucket can name: the advertised price, the registry fee it excludes, the whois privacy chipin buys, the all-in charge, and what a bucket must hold to buy one.';

grant select on public.v_domain_payees to anon, authenticated;
