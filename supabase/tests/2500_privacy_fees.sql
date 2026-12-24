-- ============================================================================
-- 2500 :: two flat fees, because they have two reasons
-- ----------------------------------------------------------------------------
-- 0029 gave an offer one flat fee for the registry charge and for whois privacy
-- together. gen.xyz is the registrar that shows why that is one column too few:
-- its .xyz is 15.00 a year including icann fees, and privacy is a dollar on top.
-- folded together the row would report a dollar of icann fee that icann does not
-- charge.
--
-- the claims this suite makes:
--
--   the registry fee and the privacy fee are separate, because one is icann's
--   and identical everywhere while the other is the registrar's own product
--
--   privacy is in the charge, not the allowance, because we buy it and the card
--   is charged it. an optional charge that we always accept is not optional
--
--   privacy is per unit: two years of a .xyz costs two dollars of privacy,
--   because the registrar sells it by the year
--
--   the charge is the three together on every row, generated, so it cannot drift
--
--   a .xyz bucket priced at the advertised number is refused, because gen.xyz
--   will charge the advertised number plus privacy
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_proj     uuid := tests.id('project');
  v_builder  uuid := tests.id('builder');
  v_cur      text;

  v_xyz      uuid;   -- priced for privacy, so it can buy
  v_adv      uuid;   -- priced at the advertised number, so it cannot
  v_gap      uuid;   -- priced above the charge, still short of the reserve

  v_c        public.contributions;
  v_res      record;
  v_row      record;
  v_d        chipin.disbursements;
  v_plan     record;
  v_p        chipin.purchases;
  v_offer    uuid;
  v_n        bigint;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  select currency into v_cur from public.projects where id = v_proj;

  -- -------------------------------------------------- gen.xyz is an option ---
  select * into v_row from public.v_domain_payees
  where payee_slug = 'gen-xyz' and resource_key = 'domain_xyz';
  if not found then
    raise exception 'expected gen.xyz to be offered for a .xyz';
  end if;
  if v_row.advertised_price_minor <> 1500 then
    raise exception 'expected gen.xyz to advertise 1500, got %', v_row.advertised_price_minor;
  end if;
  -- 15.00 including icann fees, so the registry fee is zero here
  if v_row.registry_fee_minor <> 0 then
    raise exception 'expected no registry fee at gen.xyz, got %', v_row.registry_fee_minor;
  end if;
  if v_row.privacy_fee_minor <> 100 then
    raise exception 'expected a dollar of privacy at gen.xyz, got %', v_row.privacy_fee_minor;
  end if;
  if v_row.renewal_price_minor <> 1600 then
    raise exception 'expected the charge to be 1600, got %', v_row.renewal_price_minor;
  end if;
  if v_row.funding_price_minor <> 1760 then
    raise exception 'expected 1760 to be held, got %', v_row.funding_price_minor;
  end if;

  -- the .com registrars sell privacy free, so their rows carry no privacy fee and
  -- their charges did not move when the column was split out of the registry fee
  select count(*) into v_n
  from public.v_domain_payees
  where resource_key = 'domain_com' and privacy_fee_minor <> 0;
  if v_n <> 0 then
    raise exception 'expected no privacy fee on .com, % rows have one', v_n;
  end if;
  select * into v_row from public.v_domain_payees
  where payee_slug = 'spaceship' and resource_key = 'domain_com';
  if v_row.renewal_price_minor <> 1018 or v_row.registry_fee_minor <> 20 then
    raise exception 'expected spaceship to stay at 998 + 20, got % + %',
      v_row.renewal_price_minor, v_row.registry_fee_minor;
  end if;

  -- the charge is generated from all three, so it cannot drift from its parts
  select count(*) into v_n
  from public.payee_offers
  where unit_charge_minor <> unit_price_minor + registry_fee_minor + privacy_fee_minor;
  if v_n <> 0 then
    raise exception 'expected the charge to be price plus both fees, % rows disagree', v_n;
  end if;

  -- privacy is sold by the year, so two years is two dollars of it
  if chipin.offer_cost_minor(1600, 1, 0, 0, 2) <> 3200 then
    raise exception 'expected two .xyz years to cost 3200, got %',
      chipin.offer_cost_minor(1600, 1, 0, 0, 2);
  end if;

  -- ------------------------------------------------ the shape of the buckets ---
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 601, 'a .xyz with privacy', 'domain year', 1, 1760, 10,
            'domain', 'provider', 'domain_xyz')
  returning id into v_xyz;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 602, 'a .xyz at the advertised price', 'domain year', 1, 1500, 10,
            'domain', 'provider', 'domain_xyz')
  returning id into v_adv;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 603, 'a .xyz short by the allowance', 'domain year', 1, 1700, 10,
            'domain', 'provider', 'domain_xyz')
  returning id into v_gap;

  -- -------------------------------------- the advertised price buys nothing ---
  begin
    perform public.set_item_payees(v_adv, array['gen-xyz']);
    raise exception 'expected a bucket priced at the advertised number to be refused';
  exception when check_violation then
    if sqlerrm not like '%would buy nothing%' then
      raise exception 'an advertised-price bucket was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  -- and the case that separates the charge from the reserve: 1700 covers the
  -- 1600 charge but not the 1760 it takes to hold
  begin
    perform public.set_item_payees(v_gap, array['gen-xyz']);
    raise exception 'expected a bucket short of the allowance to be refused';
  exception when check_violation then
    if sqlerrm not like '%would buy nothing%' then
      raise exception 'an allowance-short bucket was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  perform public.set_item_payees(v_xyz, array['gen-xyz']);

  -- ------------------------------------------ privacy is spent, not reserved ---
  select * into v_row from chipin.purchase_quote(v_xyz, 1760);
  if v_row.payee_slug <> 'gen-xyz' or v_row.delivered_scaled <> 1 then
    raise exception 'expected gen.xyz to deliver one year, got % / %',
      v_row.payee_slug, v_row.delivered_scaled;
  end if;
  -- 1600, not 1500: privacy is inside the cost because it is inside the charge
  if v_row.cost_minor <> 1600 then
    raise exception 'expected the quote to cost 1600 including privacy, got %', v_row.cost_minor;
  end if;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_c := public.start_contribution(v_xyz, 1, 'key-priv-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);

  select * into v_res from public.apply_payment_event('stripe', 'evt_priv_1', v_c.id, 'pi_priv_1', v_c.total_charge_minor);
  if not v_res.applied then
    raise exception 'expected the contribution to be captured';
  end if;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_d := public.request_disbursement(v_xyz, 'vendor', 'gen-xyz', 1760, 'key-priv-disb');
  perform set_config('request.jwt.claim.role', 'service_role', true);

  select * into v_plan from chipin.plan_disbursement(v_d.id);
  if not v_plan.ok or v_plan.cost_minor <> 1600 then
    raise exception 'expected a plan for 1600, got % / %', v_plan.reason, v_plan.cost_minor;
  end if;

  select id into v_offer from public.payee_offers
  where payee_slug = 'gen-xyz' and resource_key = 'domain_xyz';

  v_p := public.record_purchase(v_d.id, v_offer, 1, 'gen-xyz-renewal-7f3');

  -- the dollar of privacy is recorded as spent, because the card is charged it
  if v_p.cost_minor <> 1600 then
    raise exception 'expected 1600 spent including privacy, got %', v_p.cost_minor;
  end if;

  -- and only the allowance comes back: 1760 held, 1600 charged, 160 back
  if chipin.item_escrow_minor(v_xyz) <> 160 then
    raise exception 'expected 160 back on the bucket, got %', chipin.item_escrow_minor(v_xyz);
  end if;

  raise notice '2500 privacy fees: all assertions passed';
end $$;
