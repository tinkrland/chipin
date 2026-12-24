-- ============================================================================
-- 2300 :: an allowance, because a list price is not a budget
-- ----------------------------------------------------------------------------
-- 0027 priced a .com renewal at porkbun's list price and let a bucket be priced
-- at exactly that. a registrar charges the list price plus whatever its tax
-- rules add, so a bucket priced at 1181 is a bucket that buys nothing, and the
-- owner did nothing wrong.
--
-- the claims this suite makes:
--
--   reserve = charge plus the allowance, rounded up, because a reserve that
--   rounds down is a reserve that falls short
--
--   delivery is solved against the reserve, so a quote never promises a unit
--   the money cannot cover after tax
--
--   the allowance is never recorded as spent. the purchase records the charge
--   and the unused allowance returns to the item's escrow, which is the whole
--   reason it is a separate number from cost
--
--   a domain bucket priced at the list price is refused when it names a
--   registrar, because it would name a destination and then buy nothing
--
--   an offer with no allowance behaves exactly as it did before 0028, so the
--   inference buckets do not move
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_proj     uuid := tests.id('project');
  v_builder  uuid := tests.id('builder');
  v_cur      text;

  v_dom      uuid;   -- priced with the allowance, so it can buy
  v_cheap    uuid;   -- priced at the list price, so it cannot
  v_infer    uuid;   -- no allowance: the inference path must not move

  v_c        public.contributions;
  v_res      record;
  v_row      record;
  v_d        chipin.disbursements;
  v_plan     record;
  v_p        chipin.purchases;
  v_offer    uuid;
  v_n        bigint;
  v_q        record;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  select currency into v_cur from public.projects where id = v_proj;

  -- ------------------------------------------------- the allowance is data ---
  select count(*) into v_n
  from public.payee_offers
  where resource_key ~ '^domain_[a-z]{2,}$' and tax_bps <> 1000;
  if v_n <> 0 then
    raise exception 'expected every domain offer to carry the allowance, % do not', v_n;
  end if;

  -- and it is not smeared across offers that never asked for one
  select count(*) into v_n
  from public.payee_offers
  where resource_key !~ '^domain_[a-z]{2,}$' and tax_bps <> 0;
  if v_n <> 0 then
    raise exception 'expected no allowance outside domains, % rows have one', v_n;
  end if;

  -- --------------------------------------------------------- the arithmetic ---
  -- porkbun, a .com, one year: 1181 charged, 1300 reserved
  if chipin.offer_cost_minor(1181, 1, 0, 0, 1) <> 1181 then
    raise exception 'expected the charge to stay 1181';
  end if;
  if chipin.offer_reserve_minor(1181, 1, 0, 0, 1000, 1) <> 1300 then
    raise exception 'expected 1300 reserved for 1181 with a 10%% allowance, got %',
      chipin.offer_reserve_minor(1181, 1, 0, 0, 1000, 1);
  end if;

  -- no allowance, no change
  if chipin.offer_reserve_minor(1181, 1, 0, 0, 0, 1) <> 1181 then
    raise exception 'expected a zero allowance to reserve exactly the charge';
  end if;

  -- rounds up. 1001 * 1.025 is 1026.025, and reserving 1026 would be short.
  if chipin.offer_reserve_minor(1001, 1, 0, 0, 250, 1) <> 1027 then
    raise exception 'expected the reserve to round up to 1027, got %',
      chipin.offer_reserve_minor(1001, 1, 0, 0, 250, 1);
  end if;

  -- the allowance sits on top of the fee, not beside it: openrouter's 5.5% and
  -- its 80 cent floor are charged first, then the allowance is applied
  if chipin.offer_reserve_minor(100, 100, 550, 80, 1000, 1896)
     <> (chipin.offer_cost_minor(100, 100, 550, 80, 1896) * 11000 + 9999) / 10000 then
    raise exception 'expected the allowance to apply to the charge including the fee';
  end if;

  -- -------------------------------------------- delivery solves on reserve ---
  -- 1181 a year with the allowance is 1300 to buy one and 2599 to buy two. a
  -- budget between them buys one, and a budget of 1299 buys none.
  if chipin.offer_delivered_scaled(1181, 1, 0, 0, 1000, 0, 1299) <> 0 then
    raise exception 'expected 1299 to buy nothing, got %',
      chipin.offer_delivered_scaled(1181, 1, 0, 0, 1000, 0, 1299);
  end if;
  if chipin.offer_delivered_scaled(1181, 1, 0, 0, 1000, 0, 1300) <> 1 then
    raise exception 'expected 1300 to buy one year, got %',
      chipin.offer_delivered_scaled(1181, 1, 0, 0, 1000, 0, 1300);
  end if;
  if chipin.offer_delivered_scaled(1181, 1, 0, 0, 1000, 0, 2598) <> 1 then
    raise exception 'expected 2598 to buy one year, got %',
      chipin.offer_delivered_scaled(1181, 1, 0, 0, 1000, 0, 2598);
  end if;
  if chipin.offer_delivered_scaled(1181, 1, 0, 0, 1000, 0, 2599) <> 2 then
    raise exception 'expected 2599 to buy two years, got %',
      chipin.offer_delivered_scaled(1181, 1, 0, 0, 1000, 0, 2599);
  end if;

  -- ------------------------------------------- the options carry both numbers ---
  select * into v_row from public.v_domain_payees
  where payee_slug = 'porkbun' and resource_key = 'domain_com';
  if v_row.renewal_price_minor <> 1181 then
    raise exception 'expected the charge to be shown as 1181, got %', v_row.renewal_price_minor;
  end if;
  if v_row.funding_price_minor <> 1300 then
    raise exception 'expected the reserve to be shown as 1300, got %', v_row.funding_price_minor;
  end if;

  -- ------------------------------------------------ the shape of the buckets ---
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 401, 'a .com priced for the tax', 'domain year', 1, 1300, 10,
            'domain', 'provider', 'domain_com')
  returning id into v_dom;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 402, 'a .com priced to the penny', 'domain year', 1, 1181, 10,
            'domain', 'provider', 'domain_com')
  returning id into v_cheap;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 403, 'inference credits', 'USD of credit', 100, 100, 10000,
            'api_credits', 'category', 'inference_credits')
  returning id into v_infer;

  -- ------------------------------------------- a penny-short bucket is refused ---
  -- naming the registrar is the moment the price can be checked against it
  begin
    perform public.set_item_payees(v_cheap, array['porkbun']);
    raise exception 'expected a bucket priced at the list price to be refused';
  exception when check_violation then
    if sqlerrm not like '%would buy nothing%' then
      raise exception 'a penny-short bucket was refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  perform public.set_item_payees(v_dom, array['porkbun']);
  perform public.set_item_payees(v_infer, array['openrouter']);

  -- ------------------------------------------ an offer with no allowance is quiet ---
  select * into v_q from chipin.purchase_quote(v_infer, 2000);
  if v_q.payee_slug <> 'openrouter' or v_q.delivered_scaled <> 1895 or v_q.cost_minor <> 2000 then
    raise exception 'expected $20 to still buy 1895 cents of credit for 2000, got % / % / %',
      v_q.payee_slug, v_q.delivered_scaled, v_q.cost_minor;
  end if;

  -- ------------------------------------------------------- the purchase path ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_c := public.start_contribution(v_dom, 1, 'key-tax-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);

  select * into v_res from public.apply_payment_event('stripe', 'evt_tax_1', v_c.id, 'pi_tax_1', v_c.total_charge_minor);
  if not v_res.applied then
    raise exception 'expected the contribution to be captured';
  end if;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_d := public.request_disbursement(v_dom, 'vendor', 'porkbun', 1300, 'key-tax-disb');
  perform set_config('request.jwt.claim.role', 'service_role', true);

  select * into v_plan from chipin.plan_disbursement(v_d.id);
  if not v_plan.ok or v_plan.delivered_scaled <> 1 then
    raise exception 'expected the plan to afford one year, got %', v_plan.reason;
  end if;
  -- the plan reports the charge, not the reserve: it says what the card will be
  -- charged, and the worker authorizes the disbursement amount which already
  -- covers the allowance
  if v_plan.cost_minor <> 1181 then
    raise exception 'expected the plan to report the 1181 charge, got %', v_plan.cost_minor;
  end if;

  select id into v_offer from public.payee_offers
  where payee_slug = 'porkbun' and resource_key = 'domain_com';

  v_p := public.record_purchase(v_d.id, v_offer, 1, 'porkbun-renewal-4a1');

  if v_p.cost_minor <> 1181 then
    raise exception 'expected the purchase to record the 1181 charge, got %', v_p.cost_minor;
  end if;

  -- the allowance that was not charged is still the bucket's money
  if chipin.item_escrow_minor(v_dom) <> 119 then
    raise exception 'expected 119 of allowance back on the bucket, got %',
      chipin.item_escrow_minor(v_dom);
  end if;

  select status into v_row from chipin.disbursements where id = v_d.id;
  if v_row.status <> 'settled' then
    raise exception 'expected the renewal to settle, got %', v_row.status;
  end if;

  raise notice '2300 tax allowance: all assertions passed';
end $$;
