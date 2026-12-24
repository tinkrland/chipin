-- ============================================================================
-- 1400 :: purpose-bound money
-- The point of the slice: a bucket of GPU hours can never become cash.
-- ============================================================================

do $$
declare
  v_builder  uuid := tests.id('builder');
  v_proj     uuid;
  v_api      uuid;
  v_compute  uuid;
  v_object   uuid;
  v_novendor uuid;
  v_preset   uuid;
  v_c        public.contributions;
  v_row      record;
  v_err      text;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', '', true);

  insert into public.projects (owner_id, slug, title, status, published_at)
  values (v_builder, 'purpose-demo', 'Purpose demo', 'live', now())
  returning id into v_proj;

  -- ------------------------------------------ 1. the route follows the preset --
  select id into v_preset from public.provider_presets where category = 'api' limit 1;
  assert v_preset is not null, 'the seed should carry an api preset';

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled, provider_preset_id)
  values (v_proj, 0, 'Claude credits', 'USD of credit', 100, 100, 2000, v_preset)
  returning id into v_api;

  select gift_kind, disbursement_route into v_row from public.resource_items where id = v_api;
  assert v_row.gift_kind = 'api_credits',
    format('an api preset should be api_credits, got %s', v_row.gift_kind);
  assert v_row.disbursement_route = 'vendor_direct';

  -- ------------------------------------- 2. a vendor-backed kind cannot be cash --
  -- Asking for reimbursement on compute is not an error, it is simply ignored:
  -- the route is a consequence of the kind, never a preference.
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, disbursement_route, vendor_name)
  values (v_proj, 1, 'H100 hours', 'GPU hour', 1000, 279, 6000,
          'compute', 'reimbursement', 'RunPod')
  returning id into v_compute;

  select disbursement_route into v_row from public.resource_items where id = v_compute;
  assert v_row.disbursement_route = 'vendor_direct',
    format('compute must stay vendor_direct, got %s', v_row.disbursement_route);

  -- and the CHECK is real, not decoration: with the deriving trigger out of the
  -- way the illegal pairing is still refused
  execute 'alter table public.resource_items disable trigger resource_items_purpose_kind';
  begin
    update public.resource_items
       set gift_kind = 'compute', disbursement_route = 'reimbursement'
     where id = v_compute;
    raise exception 'expected the pairing check to refuse compute as cash';
  exception when check_violation then null;
  end;
  execute 'alter table public.resource_items enable trigger resource_items_purpose_kind';

  -- ----------------------------- 3. things you buy in person may be reimbursed --
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind)
  values (v_proj, 2, 'Desk mic', 'unit', 1, 12900, 2, 'object')
  returning id into v_object;

  select gift_kind, disbursement_route into v_row from public.resource_items where id = v_object;
  assert v_row.gift_kind = 'object';
  assert v_row.disbursement_route = 'reimbursement',
    format('an object defaults to reimbursement, got %s', v_row.disbursement_route);

  -- ----------------------------------- 4. vendor_direct needs to know the vendor --
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind)
  values (v_proj, 3, 'Unassigned credits', 'USD of credit', 100, 100, 1000, 'api_credits')
  returning id into v_novendor;

  select can_disburse into v_row from public.v_project_wishlist where item_id = v_novendor;
  assert v_row.can_disburse = false,
    'a vendor_direct bucket with no vendor cannot be disbursed';

  select can_disburse into v_row from public.v_project_wishlist where item_id = v_compute;
  assert v_row.can_disburse = true;

  -- ------------------------------- 5. the purpose freezes once backers exist --
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_c := public.start_contribution(v_compute, 1000, 'key-purpose-0001');

  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event('stripe', 'evt_purpose_1', v_c.id, 'pi_purpose_1', v_c.total_charge_minor);

  begin
    update public.resource_items set gift_kind = 'object' where id = v_compute;
    raise exception 'expected the purpose to be frozen once funded';
  exception when sqlstate '23514' then v_err := sqlerrm;
  end;
  assert v_err like '%frozen once it has backers%', format('unexpected error: %s', v_err);

  -- even the vendor is frozen, not just the kind
  begin
    update public.resource_items set vendor_name = 'Lambda' where id = v_compute;
    raise exception 'expected the vendor to be frozen too';
  exception when sqlstate '23514' then null;
  end;

  -- but an untouched bucket can still be retagged
  update public.resource_items set gift_kind = 'object' where id = v_novendor;
  assert (select gift_kind from public.resource_items where id = v_novendor) = 'object';
end $$;

\echo 'purpose: all assertions passed'
