-- ============================================================================
-- 3900. a payee nobody can buy from is not claimed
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
  v_row    chipin.disbursements;
begin
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);

  -- the fixture must start from a payee with no adapter
  update public.payees set adapter_slug = null where slug = 'nebius';

  select min(chipin.offer_reserve_minor(o.unit_charge_minor, o.unit_scale, o.fee_bps,
                                        o.fee_min_minor, o.tax_bps, o.unit_scale))
    into v_res
    from chipin.current_offers o
   where o.payee_slug = 'nebius' and o.resource_key = 'h100';
  if v_res is null then raise exception 'the suite needs a nebius h100 offer'; end if;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 1032, 'claim needs an adapter', 'hour', 1000, v_res, 10000, 'compute', 'h100')
  returning id into v_item;

  update public.resource_items set category = 'compute' where id = v_item;
  perform public.set_item_payees(v_item, array['nebius']);

  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  v_c := public.start_contribution(v_item, 4000, 'key-cna-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event('stripe', 'evt_cna_1', v_c.id, 'pi_cna_1', v_c.total_charge_minor);

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  select id into v_d from public.request_disbursement(v_item, 'vendor', 'nebius', 500, 'key-cna-d1');

  -- nobody can buy at nebius yet, so no worker may take the row. taking it and
  -- releasing it afterwards would still have spent an attempt, and three of
  -- those exhaust a request that was never buyable in the first place.
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform 1 from public.claim_disbursements('worker-x', 10);

  select * into v_row from chipin.disbursements where id = v_d;
  if v_row.attempts <> 0 or v_row.claimed_by is not null then
    raise exception 'an unadapted payee must not be claimed, attempts % by %',
      v_row.attempts, v_row.claimed_by;
  end if;
  if v_row.status <> 'requested' then
    raise exception 'the request must stay open, got %', v_row.status;
  end if;

  -- and the queue says why it is sitting there
  if (select adapter_ready from public.v_disbursement_queue where disbursement_id = v_d) is not false then
    raise exception 'the queue must show the row as not ready';
  end if;

  -- naming an adapter is what makes it claimable
  update public.payees set adapter_slug = 'nebius-issuing' where slug = 'nebius';
  insert into public.payee_adapter_categories (payee_slug, category) values ('nebius', 'compute')
  on conflict do nothing;
  perform 1 from public.claim_disbursements('worker-x', 10);

  select * into v_row from chipin.disbursements where id = v_d;
  if v_row.attempts <> 1 or v_row.claimed_by is distinct from 'worker-x' then
    raise exception 'an adapted payee must be claimable, attempts % by %',
      v_row.attempts, v_row.claimed_by;
  end if;

  -- the plan is unaffected by any of this: it was true before and after
  if (select plan_ok from public.v_disbursement_queue where disbursement_id = v_d) is not true then
    raise exception 'the money plan must not depend on the adapter';
  end if;

  raise notice 'claim needs adapter: all assertions passed';
end $$;
