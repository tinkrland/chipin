-- ============================================================================
-- 2400 :: the charge is the all-in number
-- ----------------------------------------------------------------------------
-- 0028 made a bucket reserve more than the charge so tax cannot leave it short.
-- this suite is about the charge itself: a .com renewal is not one number, and
-- the advertised price is not what the card is charged.
--
-- the claims this suite makes:
--
--   the registry fee is part of the charge, because it is knowable at listing
--   time. an allowance for a known cost is a way of not knowing something we do
--   know, and it would be recorded as spend only if it were in the charge
--
--   every reader of a price reads the generated charge column, never the
--   advertised price, so the advertised number cannot be passed by accident
--
--   the two errors are not symmetric. assuming a fee that is included
--   over-reserves and the leftover comes back. assuming it is included when it
--   is not under-reserves and refuses the purchase. unverified registrars are
--   therefore seeded as charging
--
--   a bucket priced at the advertised price is refused, because the registrar
--   will charge the advertised price plus the fee
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_proj     uuid := tests.id('project');
  v_builder  uuid := tests.id('builder');
  v_cur      text;

  v_ship     uuid;   -- priced for the fee, so it can buy
  v_cheap    uuid;   -- priced at the advertised number, so it cannot
  v_short    uuid;   -- priced above the advertised number, still short of the fee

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

  -- ------------------------------------------ the fee is in the charge ---
  -- spaceship advertises 9.98 and adds the registry fee. porkbun's page says
  -- its number already includes it, which is the one registrar that claims so.
  select * into v_row from public.v_domain_payees
  where payee_slug = 'spaceship' and resource_key = 'domain_com';
  if v_row.advertised_price_minor <> 998 then
    raise exception 'expected spaceship to advertise 998, got %', v_row.advertised_price_minor;
  end if;
  if v_row.registry_fee_minor <> 20 then
    raise exception 'expected a 20 cent registry fee at spaceship, got %', v_row.registry_fee_minor;
  end if;
  if v_row.renewal_price_minor <> 1018 then
    raise exception 'expected the charge to be 1018, got %', v_row.renewal_price_minor;
  end if;
  if v_row.funding_price_minor <> 1120 then
    raise exception 'expected 1120 to be held, got %', v_row.funding_price_minor;
  end if;

  select * into v_row from public.v_domain_payees
  where payee_slug = 'porkbun' and resource_key = 'domain_com';
  if v_row.registry_fee_minor <> 0 or v_row.renewal_price_minor <> 1181 then
    raise exception 'expected porkbun to charge its advertised 1181 with no fee, got % + %',
      v_row.renewal_price_minor, v_row.registry_fee_minor;
  end if;

  -- the fee is a registry fee, so it is the same 20 cents at every registrar
  -- that bills it separately, whatever their own price is
  select count(*) into v_n
  from public.v_domain_payees
  where resource_key = 'domain_com' and registry_fee_minor not in (0, 20);
  if v_n <> 0 then
    raise exception 'expected the registry fee to be 0 or 20 everywhere, % rows disagree', v_n;
  end if;

  -- the charge is generated, so it cannot drift from its parts
  select count(*) into v_n
  from public.payee_offers
  where unit_charge_minor <> unit_price_minor + registry_fee_minor + privacy_fee_minor;
  if v_n <> 0 then
    raise exception 'expected the charge to equal price plus fee on every offer, % disagree', v_n;
  end if;

  -- ------------------------------------------------ the shape of the buckets ---
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 501, 'a .com at spaceship', 'domain year', 1, 1120, 10,
            'domain', 'provider', 'domain_com')
  returning id into v_ship;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 502, 'a .com at the advertised price', 'domain year', 1, 998, 10,
            'domain', 'provider', 'domain_com')
  returning id into v_cheap;

  -- -------------------------------------- the advertised price is not enough ---
  begin
    perform public.set_item_payees(v_cheap, array['spaceship']);
    raise exception 'expected a bucket priced at the advertised number to be refused';
  exception when check_violation then
    if sqlerrm not like '%would buy nothing%' then
      raise exception 'an advertised-price bucket was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  -- and a bucket priced between the two answers is the case that separates
  -- them: 1100 covers the advertised price plus the allowance, and covers the
  -- advertised price with no fee, but not the charge with the fee.
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 503, 'a .com short by the fee', 'domain year', 1, 1100, 10,
            'domain', 'provider', 'domain_com')
  returning id into v_short;

  begin
    perform public.set_item_payees(v_short, array['spaceship']);
    raise exception 'expected a bucket short by the registry fee to be refused';
  exception when check_violation then
    if sqlerrm not like '%would buy nothing%' then
      raise exception 'a fee-short bucket was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  perform public.set_item_payees(v_ship, array['spaceship']);

  -- ------------------------------------------------ the fee is spent, not reserved ---
  select * into v_row from chipin.purchase_quote(v_ship, 1120);
  if v_row.payee_slug <> 'spaceship' then
    raise exception 'expected spaceship to be the payee, got %', v_row.payee_slug;
  end if;
  if v_row.delivered_scaled <> 1 then
    raise exception 'expected 1120 to buy one year, got %', v_row.delivered_scaled;
  end if;
  -- 1018, not 998: the fee is inside the cost because it is inside the charge
  if v_row.cost_minor <> 1018 then
    raise exception 'expected the quote to cost 1018 including the fee, got %', v_row.cost_minor;
  end if;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_c := public.start_contribution(v_ship, 1, 'key-fee-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);

  select * into v_res from public.apply_payment_event('stripe', 'evt_fee_1', v_c.id, 'pi_fee_1', v_c.total_charge_minor);
  if not v_res.applied then
    raise exception 'expected the contribution to be captured';
  end if;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_d := public.request_disbursement(v_ship, 'vendor', 'spaceship', 1120, 'key-fee-disb');
  perform set_config('request.jwt.claim.role', 'service_role', true);

  select * into v_plan from chipin.plan_disbursement(v_d.id);
  if not v_plan.ok then
    raise exception 'expected the plan to be ok, got %', v_plan.reason;
  end if;
  if v_plan.cost_minor <> 1018 then
    raise exception 'expected the plan to report 1018, got %', v_plan.cost_minor;
  end if;

  select id into v_offer from public.payee_offers
  where payee_slug = 'spaceship' and resource_key = 'domain_com';

  v_p := public.record_purchase(v_d.id, v_offer, 1, 'spaceship-renewal-9c2');

  -- the fee is recorded as spent, because the card is charged it
  if v_p.cost_minor <> 1018 then
    raise exception 'expected 1018 spent including the fee, got %', v_p.cost_minor;
  end if;

  -- and only the allowance comes back: 1120 held, 1018 charged, 102 back
  if chipin.item_escrow_minor(v_ship) <> 102 then
    raise exception 'expected 102 back on the bucket, got %', chipin.item_escrow_minor(v_ship);
  end if;

  raise notice '2400 registry fees: all assertions passed';
end $$;
