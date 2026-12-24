-- ============================================================================
-- 1300 :: the bucket model
-- ----------------------------------------------------------------------------
-- The five buckets from the product brief, built as real rows:
--
--   $20 in Claude credits            compute for the project
--   credits towards a build          infrastructure costs
--   LoRA training hours on an A100
--
-- The point of this file is that each one is expressed as a METERED BUCKET,
-- not as a gift, and that the unit count is what a backer reads.
-- ============================================================================

do $$
declare
  v_builder uuid := tests.id('builder');
  v_proj    uuid;
  v_credits uuid;
  v_compute uuid;
  v_build   uuid;
  v_infra   uuid;
  v_lora    uuid;
  v_c       public.contributions;
  v_row     record;
  v_n       integer;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', '', true);

  insert into public.projects (owner_id, slug, title, status, published_at)
  values (v_builder, 'buckets-demo', 'Buckets demo', 'live', now())
  returning id into v_proj;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
  values (v_proj, 0, '$20 in Claude credits', 'USD of credit', 100, 100, 2000)
  returning id into v_credits;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
  values (v_proj, 1, 'Compute for the fine-tune', 'GPU hour', 1000, 279, 6000)
  returning id into v_compute;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
  values (v_proj, 2, 'Credits towards the v2 build', 'USD of credit', 100, 100, 5000)
  returning id into v_build;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
  values (v_proj, 3, 'Infrastructure for the month', 'month', 1000, 2500, 3000)
  returning id into v_infra;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
  values (v_proj, 4, 'LoRA training on an A100', 'GPU hour', 1000, 119, 12000)
  returning id into v_lora;

  -- ------------------------------------------------ 1. the buckets add up --
  -- A $1 unit scaled by 100, twenty times, is twenty dollars. This is the
  -- whole trick: the unit's size is the funding granularity.
  select * into v_row from public.v_project_wishlist where item_id = v_credits;
  assert v_row.unit_count_target = 20, format('credits: %s units', v_row.unit_count_target);
  assert v_row.amount_target_minor = 2000, format('credits: %s minor', v_row.amount_target_minor);
  assert v_row.unit_price_minor = 100;

  select * into v_row from public.v_project_wishlist where item_id = v_compute;
  assert v_row.unit_count_target = 6;
  assert v_row.amount_target_minor = 1674, format('compute: %s minor', v_row.amount_target_minor);

  select * into v_row from public.v_project_wishlist where item_id = v_build;
  assert v_row.unit_count_target = 50;
  assert v_row.amount_target_minor = 5000;

  select * into v_row from public.v_project_wishlist where item_id = v_infra;
  assert v_row.unit_count_target = 3;
  assert v_row.amount_target_minor = 7500;

  select * into v_row from public.v_project_wishlist where item_id = v_lora;
  assert v_row.unit_count_target = 12;
  assert v_row.amount_target_minor = 1428, format('lora: %s minor', v_row.amount_target_minor);

  -- ------------------------------------------- 2. the shelf is in order ----
  select count(*) into v_n from public.v_project_wishlist where project_slug = 'buckets-demo';
  assert v_n = 5, format('expected 5 buckets, got %s', v_n);

  -- ------------------------------------------------- 3. buying one unit ----
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_c := public.start_contribution(v_compute, 1000, 'key-bucket-0001');
  assert v_c.amount_minor = 279, format('one GPU hour should be 279, got %s', v_c.amount_minor);

  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event('stripe', 'evt_bucket_1', v_c.id, 'pi_bucket_1', v_c.total_charge_minor);

  select * into v_row from public.v_project_wishlist where item_id = v_compute;
  assert v_row.unit_count_funded = 1, format('one unit funded, got %s', v_row.unit_count_funded);
  assert v_row.unit_count_available = 5, format('five units left, got %s', v_row.unit_count_available);
  assert v_row.amount_funded_minor = 279;

  -- ------------------------------- 4. a fraction does not round up to one ---
  -- Half a month of hosting is real money and real progress, but it is not a
  -- whole unit funded, and the unit still reads as available to buy.
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_c := public.start_contribution(v_infra, 500, 'key-bucket-0002');
  assert v_c.amount_minor = 1250, format('half a month should be 1250, got %s', v_c.amount_minor);

  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event('stripe', 'evt_bucket_2', v_c.id, 'pi_bucket_2', v_c.total_charge_minor);

  select * into v_row from public.v_project_wishlist where item_id = v_infra;
  assert v_row.unit_count_funded = 0, 'half a unit is not a unit funded';
  assert v_row.unit_count_available = 3, format('still 3 to buy, got %s', v_row.unit_count_available);
  assert v_row.amount_funded_minor = 1250, 'but the money still counts';

  -- --------------------------- 5. a unit too small to clear the floor ------
  -- This is the tension the brief exposes: the unit sets the granularity, but
  -- the checkout floor sets the smallest payable amount. A $1.19 GPU hour means
  -- half an hour is $0.60, which the $2.00 floor refuses. So a preset whose
  -- unit is smaller than the floor forces a multi-unit minimum purchase.
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  begin
    perform public.start_contribution(v_lora, 500, 'key-bucket-0003');
    raise exception 'expected the checkout floor to refuse a $0.60 half-hour';
  exception when sqlstate '22023' then
    null;
  end;

  -- two hours clears it
  v_c := public.start_contribution(v_lora, 2000, 'key-bucket-0004');
  assert v_c.amount_minor = 238, format('two hours should be 238, got %s', v_c.amount_minor);

  -- ------------------------------------- 5. a one-unit item is not a bucket --
  begin
    insert into public.resource_items
      (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
    values (v_proj, 5, 'Whole Dyson', 'item', 1000, 59900, 1000);
    raise exception 'expected a one-unit bucket to be refused';
  exception when sqlstate '23514' then
    null;
  end;

  -- and the same rule stops an existing bucket being shrunk into a gift
  begin
    update public.resource_items set qty_target_scaled = 1000 where id = v_compute;
    raise exception 'expected shrinking to one unit to be refused';
  exception when sqlstate '23514' then
    null;
  end;

  perform set_config('request.jwt.claim.role', 'service_role', true);
end $$;

\echo 'buckets: all assertions passed'
