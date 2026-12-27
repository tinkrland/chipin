-- ============================================================================
-- 2600 :: the floor is a per-charge cost, so the catalogue obeys it
-- ----------------------------------------------------------------------------
-- the floor protects the net from the fixed fee, and it is a property of the
-- charge, not of the unit. that makes three claims, and each one is written to
-- fail if the dead ends come back:
--
--   a bucket whose whole target is under the floor cannot be listed, because it
--   could never be funded.
--   the floor cannot be raised over a bucket that is already live.
--   a contribution may not leave a remainder smaller than the floor, because
--   that remainder could never be funded either. the bucket stays closable
--   because closing it exactly leaves nothing behind.
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_proj     uuid := tests.id('project');
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');
  v_cur      text;

  v_small    uuid;   -- a bucket whose whole target is under the floor
  v_ext      uuid;   -- an external bucket, which holds no money
  v_ten      uuid;   -- $10 at 10c a unit
  v_twenty   uuid;   -- $20 at 10c a unit
  v_fine     uuid;   -- fine grained, for the minimums view

  v_c        public.contributions;
  v_err      text;
  v_n        bigint;
  v_q        bigint;
  v_row      record;
  v_floor    bigint;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  select currency into v_cur from public.projects where id = v_proj;
  select min_checkout_minor into v_floor from chipin.settings;

  -- ------------------------------------------------------------- arithmetic ---
  -- 10 cents a unit, $2 floor: 20 units. ceil, never floor, or the answer comes
  -- back as an amount the floor then refuses.
  if chipin.min_qty_scaled(10, 100, 200) <> 2000 then
    raise exception 'expected 2000 scaled units at 10c, got %', chipin.min_qty_scaled(10, 100, 200);
  end if;
  -- $1.19 an hour, milli-hours: 2.00 / 1.19 = 1.68 hours, so 1681 milli-hours
  if chipin.min_qty_scaled(119, 1000, 200) <> 1681 then
    raise exception 'expected 1681 milli-hours at $1.19, got %', chipin.min_qty_scaled(119, 1000, 200);
  end if;
  -- $4.00 an hour: half an hour is exactly $2.00
  if chipin.min_qty_scaled(400, 1000, 200) <> 500 then
    raise exception 'expected 500 milli-hours at $4.00, got %', chipin.min_qty_scaled(400, 1000, 200);
  end if;

  -- money printed as money. this used to read "200 USD" for $2.00.
  if chipin.format_money(200, 'USD') <> 'USD 2.00' then
    raise exception 'expected USD 2.00, got %', chipin.format_money(200, 'USD');
  end if;
  if chipin.format_money(50, 'USD') <> 'USD 0.50' then
    raise exception 'expected USD 0.50, got %', chipin.format_money(50, 'USD');
  end if;
  if chipin.format_money(123456, 'USD') <> 'USD 1234.56' then
    raise exception 'expected USD 1234.56, got %', chipin.format_money(123456, 'USD');
  end if;

  -- ------------------------------------------- a bucket nobody could fund ---
  begin
    insert into public.resource_items
      (project_id, position, title, unit_label, unit_scale, unit_price_minor,
       qty_target_scaled, gift_kind)
    values (v_proj, 701, 'a fifty cent bucket', 'cu hour', 100, 10, 500, 'compute');
    raise exception 'expected an unfundable bucket to be refused';
  exception when check_violation then
    if sqlerrm not like '%can never be funded%' then
      raise exception 'refused for the wrong reason: %', sqlerrm;
    end if;
    if sqlerrm not like '%USD 0.50%' or sqlerrm not like '%USD 2.00%' then
      raise exception 'the refusal should name both amounts as money: %', sqlerrm;
    end if;
  end;

  -- an external bucket holds no money, so the floor has nothing to say about it
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, external_url)
  values (v_proj, 702, 'a 529 link', 'contribution', 1, 1, 50, 'savings',
          'https://example.com/gift/abc')
  returning id into v_ext;

  if v_ext is null then
    raise exception 'an external bucket under the floor should be allowed';
  end if;

  -- ------------------------------------------ the floor cannot strand a live one ---
  begin
    update chipin.settings set min_checkout_minor = 100000;
    raise exception 'expected a floor rise over live buckets to be refused';
  exception when check_violation then
    if sqlerrm not like '%strand%' then
      raise exception 'refused for the wrong reason: %', sqlerrm;
    end if;
  end;

  if (select min_checkout_minor from chipin.settings) <> v_floor then
    raise exception 'the floor must be unchanged after a refused rise';
  end if;

  -- ------------------------------------------------- a $10 bucket, 10c a unit ---
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind)
  values (v_proj, 703, 'ten dollars of cu hours', 'cu hour', 100, 10, 10000, 'compute')
  returning id into v_ten;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);

  -- 9.50 of a 10.00 bucket would leave 50 cents, which nothing can fund
  begin
    v_c := public.start_contribution(v_ten, 9500, 'key-floor-strand-1');
    raise exception 'expected a stranding contribution to be refused';
  exception when invalid_parameter_value then
    if sqlerrm not like '%would leave USD 0.50%' then
      raise exception 'refused for the wrong reason: %', sqlerrm;
    end if;
    if sqlerrm not like '%USD 10.00 closes it%' then
      raise exception 'the refusal should name the amount that closes it: %', sqlerrm;
    end if;
  end;

  select count(*) into v_n from public.contributions where item_id = v_ten;
  if v_n <> 0 then
    raise exception 'a refused contribution must leave no row behind, found %', v_n;
  end if;

  -- closing it exactly is allowed, and it leaves nothing behind
  v_c := public.start_contribution(v_ten, 10000, 'key-floor-strand-2');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_row from public.apply_payment_event(
    'stripe', 'evt_floor_1', v_c.id, 'pi_floor_1', v_c.total_charge_minor);

  if chipin.item_escrow_minor(v_ten) <> 1000 then
    raise exception 'expected the whole $10.00 to land, got %', chipin.item_escrow_minor(v_ten);
  end if;

  -- ------------------------------------- a $20 bucket, and the partial answer ---
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
       qty_target_scaled, gift_kind)
  values (v_proj, 704, 'twenty dollars of cu hours', 'cu hour', 100, 10, 20000, 'compute')
  returning id into v_twenty;

  -- 19.00 leaves 1.00, refused, and the message offers both ways out
  begin
    v_c := public.start_contribution(v_twenty, 19000, 'key-floor-strand-3');
    raise exception 'expected a stranding contribution to be refused';
  exception when invalid_parameter_value then
    if sqlerrm not like '%USD 20.00 closes it%' then
      raise exception 'expected the closing amount: %', sqlerrm;
    end if;
    if sqlerrm not like '%USD 18.00 leaves a remainder that can still be funded%' then
      raise exception 'expected the partial amount: %', sqlerrm;
    end if;
  end;

  -- 18.00 leaves exactly the floor, which is fundable, so it is allowed
  v_c := public.start_contribution(v_twenty, 18000, 'key-floor-strand-4');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_row from public.apply_payment_event(
    'stripe', 'evt_floor_2', v_c.id, 'pi_floor_2', v_c.total_charge_minor);

  if chipin.qty_funded(v_twenty) <> 18000 then
    raise exception 'expected 18000 funded, got %', chipin.qty_funded(v_twenty);
  end if;

  -- ------------------------------------------------------- the read surface ---
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
       qty_target_scaled, gift_kind)
  values (v_proj, 705, 'fine grained hours', 'milli-hour', 1000, 119, 10000, 'compute')
  returning id into v_fine;

  select * into v_row from public.v_item_minimums where item_id = v_fine;
  if v_row.min_qty_scaled <> 1681 then
    raise exception 'expected the view to publish 1681 milli-hours, got %', v_row.min_qty_scaled;
  end if;
  if v_row.min_amount_minor <> 200 then
    raise exception 'expected the minimum to cost exactly the floor, got %', v_row.min_amount_minor;
  end if;

  -- 1681 milli-hours at $1.19 is $2.00 rounded up, so it clears the floor
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  v_c := public.start_contribution(v_fine, v_row.min_qty_scaled, 'key-floor-fine-1');
  if v_c.amount_minor < v_floor then
    raise exception 'the published minimum must clear the floor, got %', v_c.amount_minor;
  end if;

  -- ------------------------------------------------------------- the ledger ---
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select coalesce(sum(balance_minor), 0) into v_q from chipin.v_account_balances;
  if v_q <> 0 then
    raise exception 'the ledger must balance after all of this, got %', v_q;
  end if;

  raise notice '2600 floor coherence: all assertions passed';
end $$;
