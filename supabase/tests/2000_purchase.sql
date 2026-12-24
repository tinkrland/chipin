-- ============================================================================
-- 2000 :: payee sets, binding scope, purchase quote
-- ----------------------------------------------------------------------------
-- the claims this slice makes, each written to fail if it stops holding:
--
--   a category bucket cannot promise a brand unit, because the exact model is
--   not bound, so its quantity has to be money (unit_price_minor = unit_scale)
--
--   a payee that cannot sell the resource is not a destination
--
--   the set is frozen once someone backs the item, so the destination a backer
--   saw is the destination that gets paid
--
--   a category bucket with nowhere to go cannot be backed at all
--
--   the quote is arithmetic, not judgement: for a given budget it picks the
--   payee that delivers the most, and the surcharge is part of the cost
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_proj     uuid := tests.id('project');
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');

  v_gpu      uuid;   -- category-bound compute, resource h100, gets backed
  v_gpu2     uuid;   -- same resource, never backed, so the set stays editable
  v_infer    uuid;   -- category-bound api credits, resource inference_credits
  v_claude   uuid;   -- provider-bound, unit label is the vendor's own
  v_sub      uuid;   -- for the refusal cases
  v_money    uuid;   -- category-bound but priced as a brand unit

  v_row      record;
  v_q        record;
  v_n        integer;
  v_err      text;
  v_out      text[];
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  -- ------------------------------------------------------------- fixtures ---
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 81, 'h100 hours, any cloud', 'usd', 100, 100, 5000,
            'compute', 'category', 'h100')
  returning id into v_gpu;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 82, 'inference credits, any aggregator', 'usd', 100, 100, 5000,
            'api_credits', 'category', 'inference_credits')
  returning id into v_infer;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 83, 'claude credits', 'claude_credit', 100, 100, 5000,
            'api_credits', 'provider', null)
  returning id into v_claude;

  -- ------------------------------------------------------- default is safe ---
  -- no binding declared means the narrow promise, not the broad one
  select binding_scope into v_row
  from public.resource_items
  where id = tests.id('item_gpu');

  if v_row.binding_scope <> 'provider' then
    raise exception 'expected an undeclared item to default to provider binding';
  end if;

  -- ------------------------------------- a category bucket must be money ---
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind
  ) values (v_proj, 84, 'subscription probe', 'month', 1000, 2500, 20000,
            'subscription')
  returning id into v_sub;

  begin
    update public.resource_items
       set binding_scope = 'category', resource_key = 'lovable_month'
     where id = v_sub;
    raise exception 'expected a subscription to refuse category binding';
  exception when check_violation then
    null;
  end;

  -- priced as a brand unit (1000 milli-units at $25 each is not money)
  begin
    insert into public.resource_items (
      project_id, position, title, unit_label, unit_scale, unit_price_minor,
      qty_target_scaled, gift_kind, binding_scope, resource_key
    ) values (v_proj, 85, 'brand-priced probe', 'claude credit', 1000, 100, 20000,
              'api_credits', 'category', 'claude_credit');
    raise exception 'expected a category bucket priced as a brand unit to be refused';
  exception when check_violation then
    null;
  end;

  -- and it has to name what it is buying
  begin
    insert into public.resource_items (
      project_id, position, title, unit_label, unit_scale, unit_price_minor,
      qty_target_scaled, gift_kind, binding_scope
    ) values (v_proj, 86, 'no resource probe', 'usd', 100, 100, 5000,
              'compute', 'category');
    raise exception 'expected a category bucket without a resource to be refused';
  exception when check_violation then
    null;
  end;

  -- --------------------------------------------- a payee must be able to sell ---
  begin
    insert into public.item_payees (item_id, payee_slug)
    values (v_gpu, 'anthropic');
    raise exception 'expected anthropic to be refused for an h100 bucket';
  exception when check_violation then
    null;
  end;

  -- amd sells mi300x, not h100. this is the mistake the brief invited.
  begin
    insert into public.item_payees (item_id, payee_slug)
    values (v_gpu, 'amd-developer-cloud');
    raise exception 'expected amd to be refused for an h100 bucket';
  exception when check_violation then
    null;
  end;

  -- ------------------------------------------------------- provider binding ---
  -- one payee, and the unit label finds the lab's own offer
  perform public.set_item_payees(v_claude, array['anthropic']);

  select count(*) into v_n from public.item_payees where item_id = v_claude;
  if v_n <> 1 then
    raise exception 'expected one payee on the provider-bound bucket, got %', v_n;
  end if;

  begin
    insert into public.item_payees (item_id, payee_slug)
    values (v_claude, 'openai');
    raise exception 'expected a provider-bound bucket to refuse a second payee';
  exception when check_violation then
    null;
  end;

  -- ---------------------------------------- nowhere to land, nothing to back ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);

  begin
    perform public.start_contribution(v_gpu, 300, 'key-purchase-nopayee');
    raise exception 'expected a category bucket with no payee to refuse money';
  exception when check_violation then
    null;
  end;

  -- ------------------------------------------------------------- the set ---
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  v_out := public.set_item_payees(v_gpu, array['gmicloud', 'nebius']);

  if v_out <> array['gmicloud', 'nebius']::text[] then
    raise exception 'expected the payee set back sorted, got %', v_out;
  end if;

  -- now it can be backed, through the real path rather than a raw insert
  perform public.start_contribution(v_gpu, 300, 'key-purchase-funded');
  perform set_config('request.jwt.claim.role', 'service_role', true);

  select count(*) into v_n from public.contributions where item_id = v_gpu;
  if v_n <> 1 then
    raise exception 'expected the bucket to be backed once a payee exists, got %', v_n;
  end if;

  -- ---------------------------------------------------------- frozen now ---
  begin
    insert into public.item_payees (item_id, payee_slug)
    values (v_gpu, 'openrouter');
    raise exception 'expected the payee set to be frozen once backed';
  exception when check_violation then
    null;
  end;

  begin
    delete from public.item_payees where item_id = v_gpu and payee_slug = 'nebius';
    raise exception 'expected a payee to be frozen once backed';
  exception when check_violation then
    null;
  end;

  begin
    update public.resource_items set binding_scope = 'provider' where id = v_gpu;
    raise exception 'expected the binding to be frozen once backed';
  exception when check_violation then
    null;
  end;

  begin
    update public.resource_items set resource_key = 'h200' where id = v_gpu;
    raise exception 'expected the resource to be frozen once backed';
  exception when check_violation then
    null;
  end;

  -- ------------------------------------------------------------- the quote ---
  -- $30 against an h100 set: gmi is $2.60 an hour, nebius $4.50, so gmi
  -- delivers more hours for the same money and has to win.
  select * into v_q from chipin.purchase_quote(v_gpu, 3000);

  if v_q.payee_slug <> 'gmicloud' then
    raise exception 'expected gmicloud to win the h100 quote, got %', v_q.payee_slug;
  end if;

  if v_q.delivered_scaled <> 11538 then
    raise exception 'expected 11.538 hours for $30 at $2.60/hr, got %', v_q.delivered_scaled;
  end if;

  if v_q.cost_minor <> 3000 then
    raise exception 'expected the quote to spend the budget, got %', v_q.cost_minor;
  end if;

  -- an unbacked bucket with the same resource, so the set can still change
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 87, 'h100 hours, second bucket', 'usd', 100, 100, 5000,
            'compute', 'category', 'h100')
  returning id into v_gpu2;

  perform public.set_item_payees(v_gpu2, array['gmicloud', 'nebius']);

  select * into v_q from chipin.purchase_quote(v_gpu2, 3000);
  if v_q.payee_slug <> 'gmicloud' then
    raise exception 'expected gmicloud to win before the set shrinks, got %', v_q.payee_slug;
  end if;

  -- remove the winner and the set still answers, with the other one
  delete from public.item_payees where item_id = v_gpu2 and payee_slug = 'gmicloud';

  select * into v_q from chipin.purchase_quote(v_gpu2, 3000);
  if v_q.payee_slug <> 'nebius' or v_q.delivered_scaled <> 6666 then
    raise exception 'expected 6.666 hours from nebius alone, got % at %',
      v_q.delivered_scaled, v_q.payee_slug;
  end if;

  -- ------------------------------------------- the surcharge is part of cost ---
  perform public.set_item_payees(v_infer, array['openrouter']);

  -- $20 through openrouter buys less than $20 of credit: 5.5% with an 80 cent
  -- floor. 1895 cents of credit costs exactly 2000, and one more cent does not.
  select * into v_q from chipin.purchase_quote(v_infer, 2000);

  if v_q.delivered_scaled <> 1895 then
    raise exception 'expected 1895 cents of credit for a $20 budget, got %', v_q.delivered_scaled;
  end if;

  if v_q.cost_minor <> 2000 then
    raise exception 'expected the surcharge to be inside the budget, got %', v_q.cost_minor;
  end if;

  if chipin.offer_cost_minor(100, 100, 550, 80, 1896) <= 2000 then
    raise exception 'expected one more cent of credit to break the budget';
  end if;

  -- ------------------------------------------------ a minimum is a refusal ---
  -- a newer offer with a $50 minimum hides the cheap one, so the payee drops
  -- out of the quote entirely rather than being rounded up to it
  insert into public.payee_offers (
    payee_slug, resource_key, unit_label, unit_scale, unit_price_minor,
    min_purchase_minor, captured_at
  ) values ('nebius', 'h100', 'GPU hour', 1000, 450, 5000, now() + interval '1 day');

  select * into v_q from chipin.purchase_quote(v_gpu2, 3000);
  if v_q.payee_slug is not null then
    raise exception 'expected the raised minimum to remove nebius from the quote, got %',
      v_q.payee_slug;
  end if;

  delete from public.payee_offers
  where payee_slug = 'nebius' and resource_key = 'h100'
    and min_purchase_minor = 5000;

  -- ----------------------------------------------------------- the shelf ---
  select * into v_row from public.v_item_purchase where item_id = v_gpu;
  if v_row.payee_count <> 2 or v_row.payee_slugs <> array['gmicloud', 'nebius']::text[] then
    raise exception 'expected the view to show the frozen set intact, got % / %',
      v_row.payee_count, v_row.payee_slugs;
  end if;

  if v_row.quote_payee_slug <> 'gmicloud' then
    raise exception 'expected the backed bucket to quote gmicloud';
  end if;

  select * into v_row from public.v_item_purchase where item_id = v_infer;
  if v_row.quote_payee_slug <> 'openrouter' then
    raise exception 'expected the view to carry the quote';
  end if;

  -- ------------------------------------------------------------ ownership ---
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  perform set_config('request.jwt.claim.role', 'authenticated', true);

  begin
    perform public.set_item_payees(v_infer, array['gmicloud']);
    raise exception 'expected a stranger to be refused';
  exception when insufficient_privilege then
    null;
  end;

  perform set_config('request.jwt.claim.role', 'service_role', true);

  raise notice '2000 purchase: all assertions passed';
end $$;
