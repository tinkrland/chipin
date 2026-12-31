-- ============================================================================
-- 3400: a vendor reprices under a bucket that is already listed
-- ----------------------------------------------------------------------------
-- the rule is that this is reported and never enforced. an offer row must be
-- unable to break a bucket that already exists, and the repair is an amendment.
-- ============================================================================
begin;

do $$
declare
  v_builder  uuid := tests.id('builder');
  v_backer   uuid := tests.id('stranger');
  v_proj     uuid;
  v_item     uuid;
  v_c        public.contributions;
  v_pay      record;
  v_drift    public.v_item_price_drift;
  v_n        integer;
  v_reserve  bigint;
begin
  -- a bucket on gmicloud h100, priced at today's reserve so it starts clean
  select min(chipin.offer_reserve_minor(o.unit_charge_minor, o.unit_scale, o.fee_bps,
                                        o.fee_min_minor, o.tax_bps, 1000))
    into v_reserve
    from chipin.current_offers o
   where o.payee_slug = 'gmicloud' and o.resource_key = 'h100';

  if v_reserve is null then
    raise exception 'fixture needs a gmicloud h100 offer';
  end if;

  v_proj := tests.id('project');

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 991, 'drift bucket', 'hour', 1000, v_reserve, 10000, 'compute', 'h100')
  returning id into v_item;

  insert into public.item_payees (item_id, payee_slug) values (v_item, 'gmicloud');

  -- priced at the live reserve: nothing to report
  select * into v_drift from public.v_item_price_drift where item_id = v_item;
  if v_drift.is_underpriced then
    raise exception 'a bucket priced at the live reserve must not read as underpriced';
  end if;
  if v_drift.shortfall_per_unit_minor <> 0 then
    raise exception 'expected no shortfall, got %', v_drift.shortfall_per_unit_minor;
  end if;

  -- fund it, so there is money to be short of
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  v_c := public.start_contribution(v_item, 4000, 'key-drift-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_drift_1', v_c.id, 'pi_drift_1', v_c.total_charge_minor);

  select * into v_drift from public.v_item_price_drift where item_id = v_item;
  if v_drift.escrow_minor <> v_drift.funded_reserve_minor then
    raise exception 'a bucket funded at the live reserve must have exactly enough (% vs %)',
      v_drift.escrow_minor, v_drift.funded_reserve_minor;
  end if;
  if v_drift.funded_shortfall_minor <> 0 then
    raise exception 'expected no funded shortfall, got %', v_drift.funded_shortfall_minor;
  end if;

  -- ------------------------------------------------ the vendor doubles ---
  -- a new offer row, which is how a price change is recorded
  -- now() is stable inside a transaction, so a reprice that happened after the
  -- listing has to carry a later stamp to be representable at all. in production
  -- these are separate transactions and the ordering is real.
  insert into public.payee_offers
    (payee_slug, resource_key, unit_label, unit_scale, unit_price_minor,
     fee_bps, fee_min_minor, tax_bps, source_url, captured_at)
  select o.payee_slug, o.resource_key, o.unit_label, o.unit_scale,
         o.unit_price_minor * 2, o.fee_bps, o.fee_min_minor, o.tax_bps,
         'https://example.com/gmicloud-reprice', now() + interval '1 second'
    from chipin.current_offers o
   where o.payee_slug = 'gmicloud' and o.resource_key = 'h100';

  select * into v_drift from public.v_item_price_drift where item_id = v_item;

  if not v_drift.is_underpriced then
    raise exception 'a doubled price must read as underpriced';
  end if;
  if not v_drift.repriced_since_listing then
    raise exception 'the reprice must be visible as newer than the listing';
  end if;
  if v_drift.shortfall_per_unit_minor <= 0 then
    raise exception 'a doubled price must leave a per unit shortfall, got %',
      v_drift.shortfall_per_unit_minor;
  end if;
  -- 4 of 10 units funded at the old price, so the funded quantity now costs
  -- more than the escrow holds
  if v_drift.funded_shortfall_minor <= 0 then
    raise exception 'the funded quantity must be short after a reprice, got %',
      v_drift.funded_shortfall_minor;
  end if;
  if v_drift.funded_shortfall_minor <> v_drift.funded_reserve_minor - v_drift.escrow_minor then
    raise exception 'the shortfall must be the reserve less the escrow';
  end if;

  -- ------------------------------- reported, never enforced: still fundable ---
  select * into v_drift from public.v_item_price_drift where item_id = v_item;
  if v_drift.status <> 'open' then
    raise exception 'a reprice must not change the bucket status, got %', v_drift.status;
  end if;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  v_c := public.start_contribution(v_item, 1000, 'key-drift-2');
  if v_c.id is null then
    raise exception 'a repriced bucket must still accept contributions';
  end if;

  -- ------------------------------------------- the repair is an amendment ---
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  perform public.amend_item(
    v_item,
    jsonb_build_object('unit_price_minor', v_drift.cheapest_reserve_minor),
    'gmicloud repriced h100');

  select * into v_drift from public.v_item_price_drift where item_id = v_item;
  if v_drift.is_underpriced then
    raise exception 'amending to the live reserve must clear the drift';
  end if;
  if v_drift.shortfall_per_unit_minor <> 0 then
    raise exception 'expected the per unit shortfall to clear, got %',
      v_drift.shortfall_per_unit_minor;
  end if;

  -- -------------------------------- a bucket with no payee has nothing to drift
  select count(*) into v_n
    from public.v_item_price_drift d
   where d.item_id in (select i.id from public.resource_items i
                        where i.project_id = v_proj
                          and not exists (select 1 from public.item_payees ip
                                           where ip.item_id = i.id));
  if v_n <> 0 then
    raise exception 'a bucket with no payee has no offer to compare, found % rows', v_n;
  end if;

  -- and the ledger is untouched by any of it
  if (select coalesce(sum(balance_minor), 0) from chipin.v_account_balances) <> 0 then
    raise exception 'the ledger must still balance after a reprice';
  end if;

  raise notice 'price drift: all assertions passed';
end $$;

rollback;

-- ============================================================================
-- the cheapest payee is the one that decides, and that needs two of them
-- ----------------------------------------------------------------------------
-- a provider bound bucket has exactly one payee by rule, so min and max agree
-- and the view could have used either. a category bucket is money denominated
-- and may name several, which is the only shape where the question is real.
-- ============================================================================
do $$
declare
  v_owner uuid := tests.id('builder');
  v_proj  uuid := tests.id('project');
  v_item  uuid;
  v_row   public.v_item_price_drift;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);

  -- two vendors selling the same thing at different prices
  insert into public.payee_offers
    (payee_slug, resource_key, unit_label, unit_scale, unit_price_minor,
     fee_bps, fee_min_minor, tax_bps, source_url)
  values
    ('gmicloud', 'compute', 'USD of compute', 100, 100, 0, 0, 0, 'https://example.com/gmi-compute'),
    ('nebius',   'compute', 'USD of compute', 100, 150, 0, 0, 0, 'https://example.com/nebius-compute');

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);

  insert into public.resource_items
    (project_id, position, title, description, unit_label, unit_scale,
     unit_price_minor, qty_target_scaled, gift_kind, binding_scope,
     resource_key, template_slug)
  values (v_proj, 1021, 'twenty dollars of compute', 'two vendors, one shape',
          'USD of compute', 100, 100, 2000, 'compute', 'category',
          'compute', 'compute')
  returning id into v_item;

  perform public.set_item_payees(v_item, array['gmicloud', 'nebius']);

  select * into v_row from public.v_item_price_drift where item_id = v_item;
  if v_row.item_id is null then
    raise exception 'a category bucket with two payees must be on the drift shelf';
  end if;

  -- the bucket is priced at the cheaper vendor, so it is not underpriced
  if v_row.cheapest_reserve_minor <> 100 then
    raise exception 'the cheapest payee must set the reserve, got %', v_row.cheapest_reserve_minor;
  end if;
  if v_row.is_underpriced then
    raise exception 'a bucket priced at the cheapest payee is not underpriced';
  end if;

  -- the dearer vendor reprices again. the cheapest is still nebius at 150, so
  -- the shortfall is 50 and not the 100 that the new gmi price would suggest.
  -- this is the assertion that min and max disagree on.
  insert into public.payee_offers
    (payee_slug, resource_key, unit_label, unit_scale, unit_price_minor,
     fee_bps, fee_min_minor, tax_bps, source_url, captured_at)
  values ('gmicloud', 'compute', 'USD of compute', 100, 200, 0, 0, 0,
          'https://example.com/gmi-compute-reprice', now() + interval '1 second');

  select * into v_row from public.v_item_price_drift where item_id = v_item;
  if v_row.cheapest_reserve_minor <> 150 then
    raise exception 'a reprice at the dearer vendor must not move the cheapest, got %',
      v_row.cheapest_reserve_minor;
  end if;
  if v_row.shortfall_per_unit_minor <> 50 then
    raise exception 'the shortfall is measured against the cheapest payee, got %',
      v_row.shortfall_per_unit_minor;
  end if;
  if not v_row.is_underpriced then
    raise exception 'a bucket priced under the cheapest payee must read as underpriced';
  end if;

  -- and the cheaper vendor repricing is what actually moves it
  insert into public.payee_offers
    (payee_slug, resource_key, unit_label, unit_scale, unit_price_minor,
     fee_bps, fee_min_minor, tax_bps, source_url, captured_at)
  values ('nebius', 'compute', 'USD of compute', 100, 130, 0, 0, 0,
          'https://example.com/nebius-compute-reprice', now() + interval '2 seconds');

  select * into v_row from public.v_item_price_drift where item_id = v_item;
  if v_row.cheapest_reserve_minor <> 130 then
    raise exception 'the cheapest payee moving must move the reserve, got %',
      v_row.cheapest_reserve_minor;
  end if;
  if v_row.shortfall_per_unit_minor <> 30 then
    raise exception 'the shortfall must follow the cheapest payee, got %',
      v_row.shortfall_per_unit_minor;
  end if;

  raise notice 'price drift across payees: all assertions passed';
end $$;
