-- ============================================================================
-- 3100 bucket catalogue: created first, populated later
-- ----------------------------------------------------------------------------
-- the claim being tested is an ordering, not a feature: a bucket can exist as a
-- shape with no vendor and no price, and populating it is inserting an offer.
-- so the suite starts with an empty catalogue and fills one row in.
-- ============================================================================
do $$
declare
  v_n          integer;
  v_row        record;
  v_proj       uuid := tests.id('project');
  v_owner      uuid := tests.id('builder');
  v_err        text;
  v_item       uuid;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);

  -- ------------------------------------------- the catalogue exists, empty ---
  if (select count(*) from chipin.bucket_templates) < 2 then
    raise exception 'expected the catalogue to be seeded with its shapes';
  end if;

  -- the two vendor-neutral ones, because 0025 allows only these two to be
  -- category-bound at all
  select * into v_row from public.v_bucket_catalogue where slug = 'compute';
  if v_row.binding_scope <> 'category' or v_row.gift_kind <> 'compute' then
    raise exception 'the compute shape should be a category compute bucket, got % / %',
      v_row.binding_scope, v_row.gift_kind;
  end if;

  if v_row.unit_scale <> 100 then
    raise exception 'a category bucket is money-denominated, so scale should be 100, got %', v_row.unit_scale;
  end if;

  -- nothing sells it yet
  if v_row.is_populated or v_row.payee_count <> 0 then
    raise exception 'a freshly created bucket must have no vendors, got % payees', v_row.payee_count;
  end if;

  if v_row.cheapest_reserve_minor is not null then
    raise exception 'a bucket with no vendor has no price, got %', v_row.cheapest_reserve_minor;
  end if;

  -- ------------------------------- populating it is inserting an offer -------
  insert into public.payee_offers
    (payee_slug, resource_key, unit_label, unit_scale, unit_price_minor, fee_bps, fee_min_minor, tax_bps, source_url)
  values ('gmicloud', 'compute', 'USD of compute', 100, 100, 0, 0, 1000,
          'https://example.com/compute-pricing')
  on conflict do nothing;

  select * into v_row from public.v_bucket_catalogue where slug = 'compute';
  if not v_row.is_populated or v_row.payee_count <> 1 then
    raise exception 'inserting an offer should populate the bucket, got % payees', v_row.payee_count;
  end if;

  -- 100 cents of compute, plus a 10 percent allowance
  if v_row.cheapest_reserve_minor <> 110 then
    raise exception 'expected a 110 reserve for one dollar of compute, got %', v_row.cheapest_reserve_minor;
  end if;

  if v_row.priced_at is null then
    raise exception 'a populated bucket should say when it was priced';
  end if;

  -- ------------------------------------- the shape is authoritative, not glue -
  -- a bucket listed from the template copies it, and cannot pretend to be it
  begin
    insert into public.resource_items
      (project_id, position, title, unit_label, unit_scale, unit_price_minor,
       qty_target_scaled, gift_kind, binding_scope, resource_key, template_slug)
    values (v_proj, 901, 'wrong scale', 'USD of compute', 1000, 1000, 20000,
            'compute', 'category', 'compute', 'compute');
    raise exception 'expected a scale mismatch against the template to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%scaled%', v_err;

  -- the label is part of the shape too, because it is what a backer reads
  begin
    insert into public.resource_items
      (project_id, position, title, unit_label, unit_scale, unit_price_minor,
       qty_target_scaled, gift_kind, binding_scope, resource_key, template_slug)
    values (v_proj, 902, 'wrong label', 'GPU hours', 100, 100, 20000,
            'compute', 'category', 'compute', 'compute');
    raise exception 'expected a label mismatch against the template to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%labelled%', v_err;

  -- and the resource key, so the catalogue and the price book cannot drift apart
  begin
    insert into public.resource_items
      (project_id, position, title, unit_label, unit_scale, unit_price_minor,
       qty_target_scaled, gift_kind, binding_scope, resource_key, template_slug)
    values (v_proj, 903, 'wrong key', 'USD of compute', 100, 100, 20000,
            'compute', 'category', 'h100', 'compute');
    raise exception 'expected a resource key mismatch against the template to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%resource_key%', v_err;

  -- ------------------------------------------------ the faithful copy works ---
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, binding_scope, resource_key, template_slug)
  values (v_proj, 904, 'twenty dollars of compute', 'USD of compute', 100, 100, 2000,
          'compute', 'category', 'compute', 'compute')
  returning id into v_item;

  if (select template_slug from public.resource_items where id = v_item) <> 'compute' then
    raise exception 'the bucket should remember its shape';
  end if;

  -- ------------------------------------------- a bucket may skip the catalogue -
  -- the catalogue is an offer to builders, not a gate: a bucket with no
  -- template is still a bucket, and 0025 already governs what it may bind to
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, binding_scope, resource_key)
  values (v_proj, 905, 'an ad hoc bucket', 'USD of credit', 100, 100, 2000,
          'api_credits', 'category', 'api_credits');

  -- --------------------------------------------- an inactive shape is refused -
  update chipin.bucket_templates set is_active = false where slug = 'api_credits';
  begin
    insert into public.resource_items
      (project_id, position, title, unit_label, unit_scale, unit_price_minor,
       qty_target_scaled, gift_kind, binding_scope, resource_key, template_slug)
    values (v_proj, 906, 'from a retired shape', 'USD of credit', 100, 100, 2000,
            'api_credits', 'category', 'api_credits', 'api_credits');
    raise exception 'expected a retired template to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%no longer active%', v_err;
  update chipin.bucket_templates set is_active = true where slug = 'api_credits';

  -- ------------------------------------- the category rules reach the template -
  begin
    insert into chipin.bucket_templates (slug, category, name, unit_label, unit_scale, gift_kind, binding_scope)
    values ('storage', 'storage', 'storage', 'USD of storage', 100, 'infrastructure', 'category');
    raise exception 'expected a vendor-neutral storage bucket to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%bucket_templates_category_gift%', v_err;

  begin
    insert into chipin.bucket_templates (slug, category, name, unit_label, unit_scale, gift_kind, binding_scope)
    values ('compute_hours', 'compute', 'compute hours', 'compute hour', 1000, 'compute', 'category');
    raise exception 'expected a category bucket priced in hours to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%bucket_templates_category_is_money%', v_err;

  -- ---------------------------------------------------- the ledger is untouched -
  if (select coalesce(sum(balance_minor), 0) from chipin.v_account_balances) <> 0 then
    raise exception 'the catalogue must not move money';
  end if;

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  raise notice 'bucket catalogue: all assertions passed';
end $$;

\echo 'bucket catalogue: all assertions passed'
