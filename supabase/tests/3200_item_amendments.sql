-- ============================================================================
-- 3200 item amendments: correcting a live bucket without cheating it
-- ----------------------------------------------------------------------------
-- the gap this closes: once one contribution was paid, the price, the target and
-- the unit size were frozen forever, so a bucket that was mispriced or
-- under-set could never be corrected and the only exit was to close it and lose
-- the backers the correction was for.
--
-- what is asserted here is the line between bookkeeping and theft: the size of a
-- unit never moves, the target never falls below what is funded, the price may
-- move, and every move is recorded by the change rather than by the caller.
-- ============================================================================
do $$
declare
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');
  v_proj     uuid := tests.id('project');
  v_item     uuid;
  v_c        public.contributions;
  v_pay      record;
  v_row      public.resource_items;
  v_log      record;
  v_err      text;
  v_n        integer;
  v_events   integer;
begin
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 961, 'ten hours of h100', 'hour', 1, 260, 10, 'compute', 'h100')
  returning id into v_item;

  perform public.set_item_payees(v_item, array['gmicloud']);

  -- someone chips in, so the bucket is now live money
  v_c := public.start_contribution(v_item, 4, 'key-amend-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_amend_1', v_c.id, 'pi_amend_1', v_c.total_charge_minor);

  if chipin.qty_funded(v_item) <> 4 then
    raise exception 'expected 4 hours funded, got %', chipin.qty_funded(v_item);
  end if;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  select count(*) into v_events from chipin.domain_events
  where type = 'item.amended' and aggregate_id = v_item;

  -- ------------------------------------------------------- what may move ---
  -- the ask can go up: a target was under-set and the build needs more
  v_row := public.amend_item(v_item, jsonb_build_object('qty_target_scaled', 20), 'the build needs 20 hours');

  if v_row.qty_target_scaled <> 20 then
    raise exception 'expected the target raised to 20, got %', v_row.qty_target_scaled;
  end if;

  -- the price can move either way, because the purchase cost is recomputed from
  -- the offer at fulfilment and the units already bought stay bought
  v_row := public.amend_item(v_item, jsonb_build_object('unit_price_minor', 300), 'gmi moved their price');

  if v_row.unit_price_minor <> 300 then
    raise exception 'expected the price raised to 300, got %', v_row.unit_price_minor;
  end if;

  -- and the words are always the owner's to fix
  v_row := public.amend_item(v_item, jsonb_build_object('title', 'twenty hours of h100'), null);
  if v_row.title <> 'twenty hours of h100' then
    raise exception 'expected the title changed, got %', v_row.title;
  end if;

  -- ------------------------------------------------ every move is recorded ---
  select count(*) into v_n from chipin.item_amendments where item_id = v_item;
  if v_n <> 3 then
    raise exception 'expected three amendments recorded, got %', v_n;
  end if;

  select * into v_log from chipin.item_amendments
  where item_id = v_item and changes @> '[{"field": "unit_price_minor"}]'::jsonb;

  if v_log is null then
    raise exception 'the price change was not recorded';
  end if;
  if (v_log.changes -> 0 ->> 'from')::bigint <> 260 or (v_log.changes -> 0 ->> 'to')::bigint <> 300 then
    raise exception 'the record must hold what it was and what it is, got %', v_log.changes;
  end if;
  if v_log.amended_by <> v_builder then
    raise exception 'the record must say who, got %', v_log.amended_by;
  end if;

  -- the reason survives when one is given and is absent when it is not
  if (select reason from chipin.item_amendments
      where item_id = v_item and changes @> '[{"field": "qty_target_scaled"}]'::jsonb) <> 'the build needs 20 hours' then
    raise exception 'the amendment reason was not kept';
  end if;
  if (select reason from chipin.item_amendments
      where item_id = v_item and changes @> '[{"field": "title"}]'::jsonb) is not null then
    raise exception 'an amendment with no reason must record none';
  end if;

  select count(*) into v_n from chipin.domain_events
  where type = 'item.amended' and aggregate_id = v_item;
  if v_n <> v_events + 3 then
    raise exception 'each amendment must be announced once, expected % got %', v_events + 3, v_n;
  end if;

  -- ---------------------------------------------- what may not move, ever ---
  -- the size of a unit is what every existing contribution was measured in, so
  -- the RPC will not even carry the field
  begin
    perform public.amend_item(v_item, jsonb_build_object('unit_scale', 100), 'nope');
    raise exception 'expected the unit size to be refused';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%cannot change unit_scale%', v_err;

  -- and the invariant is the trigger's, not the RPC's: a direct update that
  -- never touches amend_item is refused too, which is the layer that counts
  begin
    update public.resource_items set unit_scale = 100 where id = v_item;
    raise exception 'expected a direct unit size change to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%unit size cannot change%', v_err;

  -- same for the target floor, without the RPC in the way
  begin
    update public.resource_items set qty_target_scaled = 2 where id = v_item;
    raise exception 'expected a direct target cut to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%already funded%', v_err;

  -- the target cannot be lowered under the money already in
  begin
    perform public.amend_item(v_item, jsonb_build_object('qty_target_scaled', 2), 'nope');
    raise exception 'expected a target below the funded quantity to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%already funded%', v_err;

  -- where the money can go is still frozen by 0019 and 0025
  begin
    perform public.amend_item(v_item, jsonb_build_object('gift_kind', 'object'), 'nope');
    raise exception 'expected a patch naming a frozen field to be refused';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%cannot change gift_kind%', v_err;

  -- and a patch that names nothing real is a mistake, not a no-op
  begin
    perform public.amend_item(v_item, '{}'::jsonb, 'nope');
    raise exception 'expected an empty patch to be refused';
  exception when sqlstate '22023' then
    null;
  end;

  -- ------------------------------------------------ who may amend, and when ---
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  begin
    perform public.amend_item(v_item, jsonb_build_object('title', 'mine now'), 'nope');
    raise exception 'expected a stranger to be refused';
  exception when insufficient_privilege then
    null;
  end;

  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  -- the log is a history, so it cannot be rewritten
  begin
    update chipin.item_amendments set reason = 'tidied' where item_id = v_item;
    raise exception 'expected the amendment log to refuse an update';
  exception when sqlstate '23514' then
    null;
  end;
  begin
    delete from chipin.item_amendments where item_id = v_item;
    raise exception 'expected the amendment log to refuse a delete';
  exception when sqlstate '23514' then
    null;
  end;

  -- -------------------------------------------- a spent bucket is history ---
  -- the amended target has to be met before anything can be spent, which is the
  -- point of raising it rather than a way around it
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  v_c := public.start_contribution(v_item, 16, 'key-amend-2');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_amend_2', v_c.id, 'pi_amend_2', v_c.total_charge_minor);

  select * into v_row from public.resource_items where id = v_item;
  if v_row.status <> 'funded' then
    raise exception 'expected the amended bucket to reach funded at 20, status is %', v_row.status;
  end if;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  perform public.add_item_proof(v_item, 'receipt', 'https://example.com/h100-4h.pdf', '4 hours bought', 1040);
  perform public.fulfil_item(v_item);

  begin
    perform public.amend_item(v_item, jsonb_build_object('title', 'too late'), 'nope');
    raise exception 'expected a fulfilled bucket to refuse amendment';
  exception when sqlstate '22023' then
    null;
  end;

  -- ------------------------------------------- a backer can see the history ---
  select * into v_log from public.v_item_amendments where item_id = v_item limit 1;
  if v_log is null then
    raise exception 'the amendment history must be visible on a live project';
  end if;

  -- ------------------------------------------------- the ledger is untouched ---
  if (select coalesce(sum(balance_minor), 0) from chipin.v_account_balances) <> 0 then
    raise exception 'amending a bucket must not move money';
  end if;

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  raise notice 'item amendments: all assertions passed';
end $$;

\echo 'item amendments: all assertions passed'
