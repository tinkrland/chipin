-- ============================================================================
-- 1600 :: the external route
-- 529 is not escrow. A bucket we do not fund must refuse to be funded.
-- ============================================================================

do $$
declare
  v_builder uuid := tests.id('builder');
  v_backer  uuid := tests.id('stranger');
  v_proj    uuid;
  v_529     uuid;
  v_err     text;
  v_row     record;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', '', true);

  -- a baby shower: the parent hosts, the child is the beneficiary
  insert into public.projects
    (owner_id, slug, title, status, published_at, kind, beneficiary_kind, beneficiary_name, ends_at)
  values (v_builder, 'external-demo', 'Ada is turning one', 'live', now(),
          'event', 'child', 'Ada', current_date + 30)
  returning id into v_proj;

  -- ------------------------------------- a savings bucket needs a destination --
  begin
    insert into public.resource_items
      (project_id, position, title, unit_label, unit_scale, unit_price_minor,
       qty_target_scaled, gift_kind)
    values (v_proj, 0, '529 for Ada', 'USD', 100, 100, 5000, 'savings');
    raise exception 'expected a savings bucket with no link to be refused';
  exception when sqlstate '23514' then v_err := sqlerrm;
  end;
  assert v_err like '%needs its destination%', format('unexpected error: %s', v_err);

  -- ------------------------------- and a plan has to name who it is for, by law --
  declare
    v_bare uuid;
  begin
    insert into public.projects (owner_id, slug, title, status, published_at, kind, ends_at)
    values (v_builder, 'external-bare', 'Bare registry', 'live', now(), 'personal', current_date + 30)
    returning id into v_bare;

    begin
      insert into public.resource_items
        (project_id, position, title, unit_label, unit_scale, unit_price_minor,
         qty_target_scaled, gift_kind, external_url)
      values (v_bare, 0, '529 for nobody', 'USD', 100, 100, 5000, 'savings',
              'https://www.ugift529.com/gift?code=XYZ');
      raise exception 'expected a savings bucket with no beneficiary to be refused';
    exception when sqlstate '23514' then v_err := sqlerrm;
    end;
    assert v_err like '%needs a designated beneficiary%', format('unexpected error: %s', v_err);

    -- and a non-self beneficiary must be named on the registry itself
    begin
      update public.projects set beneficiary_kind = 'child' where id = v_bare;
      raise exception 'expected an unnamed child beneficiary to be refused';
    exception when sqlstate '23514' then null;
    end;
  end;

  -- ------------------------------------------------- and it is not vendor_direct --
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, external_url)
  values (v_proj, 0, '529 for Ada', 'USD', 100, 100, 5000, 'savings',
          'https://www.ugift529.com/gift?code=ABC123')
  returning id into v_529;

  select gift_kind, disbursement_route, external_url, chipin_holds_funds
    into v_row
  from public.v_project_wishlist where item_id = v_529;

  assert v_row.gift_kind = 'savings';
  assert v_row.disbursement_route = 'external',
    format('a 529 must be external, got %s', v_row.disbursement_route);
  assert v_row.chipin_holds_funds = false,
    'chipin must never claim to hold money it does not hold';

  -- ------------------------------------------------- the route cannot be forced --
  -- not refused, just not a choice: the trigger puts it back
  update public.resource_items set disbursement_route = 'vendor_direct' where id = v_529;
  assert (select disbursement_route from public.resource_items where id = v_529) = 'external',
    'savings must stay on the external route';

  -- ------------------------------------- and nobody can pay chipin for it either --
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  begin
    perform public.start_contribution(v_529, 5000, 'key-external-0001');
    raise exception 'expected a contribution to an external bucket to be refused';
  exception when sqlstate '23514' then v_err := sqlerrm;
  end;
  assert v_err like '%funded directly at its destination%', format('unexpected error: %s', v_err);

  -- the guard sits on the money table, so it also refuses a direct insert that
  -- never went through the RPC at all
  perform set_config('request.jwt.claim.role', 'service_role', true);
  begin
    insert into public.contributions
      (project_id, item_id, contributor_id, qty_scaled, amount_minor, currency,
       status, idempotency_key, quote_expires_at)
    values (v_proj, v_529, v_backer, 5000, 5000, 'USD', 'pending',
            'key-external-direct', now() + interval '15 minutes');
    raise exception 'expected the table guard to refuse a direct insert';
  exception when sqlstate '23514' then null;
  end;

  -- ------------------------------------------------ nothing was reserved by it --
  assert (select count(*) from public.contributions where item_id = v_529) = 0,
    'no contribution may exist for a bucket chipin does not fund';

  -- -------------------------------- a vendor bucket is still fundable, as before --
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, vendor_name)
  values (v_proj, 1, 'Anthropic credits', 'USD of credit', 100, 100, 2000,
          'api_credits', 'Anthropic')
  returning id into v_529;

  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform public.start_contribution(v_529, 500, 'key-external-0002');
  assert (select count(*) from public.contributions where item_id = v_529) = 1,
    'the guard must not block the normal vendor path';
end $$;

\echo 'external: all assertions passed'
