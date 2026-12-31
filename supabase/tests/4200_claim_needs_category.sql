-- ============================================================================
-- 4200. a claim needs the adapter to say it can buy this kind of thing
-- ============================================================================
do $$
declare
  v_owner  uuid := tests.id('builder');
  v_backer uuid := tests.id('stranger');
  v_proj   uuid := tests.id('project');
  v_item   uuid;
  v_res    bigint;
  v_c      public.contributions;
  v_d      uuid;
  v_n      integer;
begin
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);

  select min(chipin.offer_reserve_minor(o.unit_charge_minor, o.unit_scale, o.fee_bps,
                                        o.fee_min_minor, o.tax_bps, o.unit_scale))
    into v_res
    from chipin.current_offers o
   where o.payee_slug = 'gmicloud' and o.resource_key = 'h100';
  if v_res is null then raise exception 'the suite needs a gmicloud h100 offer'; end if;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 1099, 'claim needs a category', 'hour', 1000, v_res, 10000, 'compute', 'h100')
  returning id into v_item;

  update public.resource_items set category = 'compute' where id = v_item;
  perform public.set_item_payees(v_item, array['gmicloud']);

  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  v_c := public.start_contribution(v_item, 4000, 'key-cnc-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event('stripe', 'evt_cnc_1', v_c.id, 'pi_cnc_1', v_c.total_charge_minor);

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  select id into v_d from public.request_disbursement(v_item, 'vendor', 'gmicloud', 500, 'key-cnc-d1');

  -- an adapter that has not said what it can buy is not claimable
  update public.payees set adapter_slug = 'gmicloud-issuing' where slug = 'gmicloud';
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select count(*) into v_n from public.claim_disbursements('worker-cat', 100);
  if v_n <> 0 then
    raise exception 'an adapter that declared no category must not be claimed, got %', v_n;
  end if;

  -- declaring the wrong kind of thing is still not a claim
  insert into public.payee_adapter_categories (payee_slug, category) values ('gmicloud', 'api');
  select count(*) into v_n from public.claim_disbursements('worker-cat', 100);
  if v_n <> 0 then
    raise exception 'an adapter that declared another category must not be claimed, got %', v_n;
  end if;

  -- the matching declaration is what makes it claimable
  insert into public.payee_adapter_categories (payee_slug, category) values ('gmicloud', 'compute');
  select count(*) into v_n from public.claim_disbursements('worker-cat', 100);
  if v_n <> 1 then
    raise exception 'the matching declaration must make it claimable, got %', v_n;
  end if;

  -- and taking the declaration away takes the claimability with it
  delete from public.payee_adapter_categories where payee_slug = 'gmicloud' and category = 'compute';
  update chipin.disbursements set claim_expires_at = now() - interval '1 minute' where id = v_d;
  select count(*) into v_n from public.claim_disbursements('worker-cat2', 100);
  if v_n <> 0 then
    raise exception 'removing the declaration must remove claimability, got %', v_n;
  end if;

  raise notice 'claim needs category: all assertions passed';
end $$;
