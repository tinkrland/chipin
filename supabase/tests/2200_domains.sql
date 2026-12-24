-- ============================================================================
-- 2200 :: domains, five registrars and a tld-scoped price
-- ----------------------------------------------------------------------------
-- the claims this slice makes, each written to fail if it stops holding:
--
--   a domain lives at one registrar, so a domain bucket names one payee and is
--   provider-bound. a category-bound domain bucket would promise a renewal at
--   whichever registrar won the quote, and that registrar cannot renew a domain
--   it does not hold
--
--   a renewal price depends on the tld, so the resource is domain_<tld> and a
--   bare `domain` is refused rather than priced as if every tld cost the same
--
--   a year does not divide, so unit_scale is 1
--
--   a domain bucket may only be paid at a registrar, and may not be backed
--   before one is named
--
--   the five registrars are queryable options with a price and a source
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_proj     uuid := tests.id('project');
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');
  v_cur      text;

  v_dom      uuid;   -- the good domain bucket, paid at porkbun
  v_dev      uuid;   -- a tld with no offer row
  v_bare     uuid;   -- a domain bucket with no registrar yet

  v_c        public.contributions;
  v_res      record;
  v_row      record;
  v_d        chipin.disbursements;
  v_plan     record;
  v_p        chipin.purchases;
  v_offer    uuid;
  v_n        integer;
  v_bal      bigint;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  select currency into v_cur from public.projects where id = v_proj;

  -- ------------------------------------------------ the registrars are registrars ---
  -- six of them since 0030 added gen.xyz, which sells .xyz and not .com, so the
  -- .com options below are still five
  select count(*) into v_n from public.payees where payee_kind = 'registrar';
  if v_n <> 6 then
    raise exception 'expected six registrars, got %', v_n;
  end if;

  select count(*) into v_n
  from public.v_domain_payees
  where resource_key = 'domain_com';
  if v_n <> 5 then
    raise exception 'expected five .com options, got %', v_n;
  end if;

  -- the options are ordered cheapest first, which is the only useful order for
  -- a list a person reads
  select payee_slug into v_row from public.v_domain_payees
  where resource_key = 'domain_com' limit 1;
  if v_row.payee_slug <> 'spaceship' then
    raise exception 'expected the cheapest .com to be spaceship, got %', v_row.payee_slug;
  end if;

  -- ------------------------------------------------------- the shape of one ---
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 301, 'another year of the .com', 'domain year', 1, 1300, 10,
            'domain', 'provider', 'domain_com')
  returning id into v_dom;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 302, 'a .dev domain', 'domain year', 1, 1500, 10,
            'domain', 'provider', 'domain_dev')
  returning id into v_dev;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 303, 'a .com with no registrar named', 'domain year', 1, 1300, 10,
            'domain', 'provider', 'domain_com')
  returning id into v_bare;

  -- the route follows the kind, the same way every other vendor kind does
  select disbursement_route into v_row from public.resource_items where id = v_dom;
  if v_row.disbursement_route <> 'vendor_direct' then
    raise exception 'expected a domain bucket to route to a vendor, got %', v_row.disbursement_route;
  end if;

  -- --------------------------------------------- what a domain bucket is not ---
  -- every refusal below is asserted by message, not just by class. a bare
  -- `when check_violation` passes for the wrong reason: a category-bound domain
  -- bucket is also caught by 0025's money-units rule, and an aggregator payee is
  -- also caught by the offer guard. asserting the sentence is what proves this
  -- slice's guards are the ones speaking.

  -- a category-bound domain bucket, priced as money so 0025's rule is satisfied
  -- and the binding guard is the one that has to speak
  begin
    insert into public.resource_items (
      project_id, position, title, unit_label, unit_scale, unit_price_minor,
      qty_target_scaled, gift_kind, binding_scope, resource_key
    ) values (v_proj, 304, 'a domain shopped across registrars', 'usd', 100, 100, 1000,
              'domain', 'category', 'domain_com');
    raise exception 'expected a category-bound domain bucket to be refused';
  exception when check_violation then
    if sqlerrm not like '%one registrar%' then
      raise exception 'a category-bound domain bucket was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  begin
    insert into public.resource_items (
      project_id, position, title, unit_label, unit_scale, unit_price_minor,
      qty_target_scaled, gift_kind, binding_scope, resource_key
    ) values (v_proj, 305, 'a domain priced like gpu hours', 'domain year', 1, 1181, 10,
              'domain', 'provider', 'h100');
    raise exception 'expected a domain bucket without a tld to be refused';
  exception when check_violation then
    if sqlerrm not like '%tld-scoped%' then
      raise exception 'a domain bucket without a tld was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  begin
    insert into public.resource_items (
      project_id, position, title, unit_label, unit_scale, unit_price_minor,
      qty_target_scaled, gift_kind, binding_scope, resource_key
    ) values (v_proj, 306, 'a compute bucket wearing a domain key', 'GPU hour', 1000, 260, 10000,
              'compute', 'category', 'domain_com');
    raise exception 'expected a domain resource on a compute bucket to be refused';
  exception when check_violation then
    if sqlerrm not like '%belongs to a domain bucket%' then
      raise exception 'a compute bucket with a domain key was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  begin
    insert into public.resource_items (
      project_id, position, title, unit_label, unit_scale, unit_price_minor,
      qty_target_scaled, gift_kind, binding_scope, resource_key
    ) values (v_proj, 307, 'half a domain year', 'domain year', 100, 1181, 1000,
              'domain', 'provider', 'domain_com');
    raise exception 'expected a divisible domain year to be refused';
  exception when check_violation then
    if sqlerrm not like '%does not divide%' then
      raise exception 'a divisible domain year was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  -- ------------------------------------------------------- who may be paid ---
  -- an aggregator WITH a domain price, so the offer guard is satisfied and the
  -- registrar guard is the only thing left to refuse it. without this row the
  -- test passes for the wrong reason and the guard could be deleted silently.
  insert into public.payee_offers
    (payee_slug, resource_key, unit_label, unit_scale, unit_price_minor, source_url)
  values ('openrouter', 'domain_com', 'domain year', 1, 900, 'https://openrouter.ai');

  begin
    perform public.set_item_payees(v_dom, array['openrouter']);
    raise exception 'expected an aggregator to be refused for a domain bucket';
  exception when check_violation then
    if sqlerrm not like '%not a registrar%' then
      raise exception 'an aggregator was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  delete from public.payee_offers
  where payee_slug = 'openrouter' and resource_key = 'domain_com';

  -- a tld with no price row cannot be listed, because the payee guard needs an
  -- offer for the resource. the absence of a row is the enforcement.
  begin
    perform public.set_item_payees(v_dev, array['porkbun']);
    raise exception 'expected a tld with no offer to be refused';
  exception when check_violation then
    if sqlerrm not like '%has no offer for domain_dev%' then
      raise exception 'a tld with no offer was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  -- one registrar, because the domain is held at one registrar
  begin
    perform public.set_item_payees(v_dom, array['porkbun', 'spaceship']);
    raise exception 'expected two registrars to be refused on a provider bucket';
  exception when check_violation then
    if sqlerrm not like '%exactly one payee%' then
      raise exception 'two registrars were refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  perform public.set_item_payees(v_dom, array['porkbun']);

  -- ------------------------------------------------- nobody named, no money ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);

  begin
    perform public.start_contribution(v_bare, 1, 'key-dom-no-payee');
    raise exception 'expected a domain bucket with no registrar to refuse money';
  exception when check_violation then
    if sqlerrm not like '%no payee yet%' then
      raise exception 'a domain bucket with no registrar was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  v_c := public.start_contribution(v_dom, 1, 'key-dom-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_res from public.apply_payment_event('stripe', 'evt_dom_1', v_c.id, 'pi_dom_1', v_c.total_charge_minor);
  if not v_res.applied then
    raise exception 'expected the domain contribution to be captured';
  end if;

  -- 1300 held: porkbun's 1181 charge plus the 10% allowance. 0028 is why.
  if chipin.item_escrow_minor(v_dom) <> 1300 then
    raise exception 'expected 1300 held for one domain year, got %', chipin.item_escrow_minor(v_dom);
  end if;

  -- ---------------------------------------------------------- the quote ---
  select * into v_row from chipin.purchase_quote(v_dom);
  if v_row.payee_slug <> 'porkbun' then
    raise exception 'expected the quote to name the one registrar, got %', v_row.payee_slug;
  end if;
  -- the charge is the registrar's 1181. the allowance is reserved, not spent,
  -- so the cost the quote reports does not include it.
  if v_row.delivered_scaled <> 1 or v_row.cost_minor <> 1181 then
    raise exception 'expected $11.81 to buy one domain year, got % for %',
      v_row.delivered_scaled, v_row.cost_minor;
  end if;

  -- ------------------------------------------------------- the purchase ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  v_d := public.request_disbursement(v_dom, 'vendor', 'porkbun', 1300, 'key-dom-disb');
  perform set_config('request.jwt.claim.role', 'service_role', true);

  select * into v_plan from chipin.plan_disbursement(v_d.id);
  if not v_plan.ok or v_plan.payee_slug <> 'porkbun' or v_plan.delivered_scaled <> 1 then
    raise exception 'expected one domain year at porkbun, got % (%)', v_plan.reason, v_plan.payee_slug;
  end if;
  if v_plan.unit_label <> 'domain year' then
    raise exception 'expected the plan to say what a unit is, got %', v_plan.unit_label;
  end if;

  select id into v_offer from public.payee_offers
  where payee_slug = 'porkbun' and resource_key = 'domain_com';

  v_p := public.record_purchase(v_d.id, v_offer, 1, 'porkbun-renewal-9f2');

  if v_p.cost_minor <> 1181 or v_p.delivered_scaled <> 1 then
    raise exception 'expected one year for 1181, got % for %', v_p.delivered_scaled, v_p.cost_minor;
  end if;

  -- the allowance was not charged, so it comes back to the bucket instead of
  -- being recorded as spent. 1300 held, 1181 charged, 119 back.
  v_bal := chipin.item_escrow_minor(v_dom);
  if v_bal <> 119 then
    raise exception 'expected the unused allowance back on the bucket, got %', v_bal;
  end if;

  select status into v_row from chipin.disbursements where id = v_d.id;
  if v_row.status <> 'settled' then
    raise exception 'expected the renewal to settle, got %', v_row.status;
  end if;

  -- a renewal is not a reimbursement: the money never touches a person
  if v_d.destination_kind <> 'vendor' then
    raise exception 'expected a domain renewal to pay the vendor, got %', v_d.destination_kind;
  end if;

  raise notice '2200 domains: all assertions passed';
end $$;
