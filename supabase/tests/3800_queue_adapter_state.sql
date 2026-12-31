-- ============================================================================
-- 3800. the queue tells readiness apart from the money plan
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
  v_q      public.v_disbursement_queue;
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
  values (v_proj, 1031, 'queue readiness', 'hour', 1000, v_res, 10000, 'compute', 'h100')
  returning id into v_item;

  perform public.set_item_payees(v_item, array['gmicloud']);

  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  v_c := public.start_contribution(v_item, 4000, 'key-qas-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event('stripe', 'evt_qas_1', v_c.id, 'pi_qas_1', v_c.total_charge_minor);

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  select id into v_d from public.request_disbursement(v_item, 'vendor', 'gmicloud', 500, 'key-qas-d1');

  -- the money plan is fine: the offer covers the amount
  select * into v_q from public.v_disbursement_queue where disbursement_id = v_d;
  if v_q.plan_ok is not true then
    raise exception 'the money plan should stand on its own, reason %', v_q.plan_reason;
  end if;

  -- and nobody can buy it yet, which is now visible beside the plan
  if v_q.adapter_ready is not false then
    raise exception 'a payee with no adapter must read as not ready, got %', v_q.adapter_ready;
  end if;
  if v_q.adapter_slug is not null then
    raise exception 'a payee with no adapter must have no slug, got %', v_q.adapter_slug;
  end if;

  -- giving the payee an adapter changes readiness and leaves the plan alone
  update public.payees set adapter_slug = 'gmicloud-issuing' where slug = 'gmicloud';

  select * into v_q from public.v_disbursement_queue where disbursement_id = v_d;
  if v_q.adapter_ready is not true then
    raise exception 'an adapted payee must read as ready, got %', v_q.adapter_ready;
  end if;
  if v_q.adapter_slug is distinct from 'gmicloud-issuing' then
    raise exception 'the queue must name the adapter, got %', v_q.adapter_slug;
  end if;
  if v_q.plan_ok is not true then
    raise exception 'an adapter must not change the money plan, reason %', v_q.plan_reason;
  end if;

  -- readiness is a vendor question: a reimbursement pays a person, so there is
  -- no adapter to be missing and the column says nothing rather than false
  if exists (select 1 from public.v_disbursement_queue q
              where q.destination_kind <> 'vendor' and q.adapter_ready is not null) then
    raise exception 'readiness must be null where no vendor is involved';
  end if;

  raise notice 'queue adapter state: all assertions passed';
end $$;
