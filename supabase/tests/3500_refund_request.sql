-- ============================================================================
-- 3500. a refund can be asked for
-- ----------------------------------------------------------------------------
-- refund_contribution is the operator door and stays service_role only. this
-- suite is about the other door: a backer and an owner, and the money rules that
-- apply to both of them regardless of who is asking.
-- ============================================================================
do $$
declare
  v_owner   uuid := tests.id('builder');
  v_backer  uuid := tests.id('stranger');
  v_third   uuid := gen_random_uuid();
  v_proj    uuid := tests.id('project');
  v_item    uuid;
  v_reserve bigint;
  v_c       public.contributions;
  v_c2      public.contributions;
  v_row     public.contributions;
  v_escrow  bigint;
  v_err     text;
  v_c3      public.contributions;
  v_c4      public.contributions;
  v_d1      uuid;
  v_d2      uuid;
  v_esc     bigint;
begin
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);

  select min(chipin.offer_reserve_minor(o.unit_charge_minor, o.unit_scale, o.fee_bps,
                                        o.fee_min_minor, o.tax_bps, o.unit_scale))
    into v_reserve
    from chipin.current_offers o
   where o.payee_slug = 'gmicloud' and o.resource_key = 'h100';
  if v_reserve is null then raise exception 'the suite needs a gmicloud h100 offer'; end if;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 981, 'refund me', 'hour', 1000, v_reserve, 10000, 'compute', 'h100')
  returning id into v_item;

  perform public.set_item_payees(v_item, array['gmicloud']);

  -- ------------------------------------------------ a backer asks, and gets ---
  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  v_c := public.start_contribution(v_item, 4000, 'key-rr-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event(
    'stripe', 'evt_rr_1', v_c.id, 'pi_rr_1', v_c.total_charge_minor);

  v_escrow := chipin.item_escrow_minor(v_item);

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  v_row := public.request_refund(v_c.id, 'changed my mind');

  assert v_row.status = 'refunded', format('the backer must be able to refund, status is %s', v_row.status);
  assert v_row.refunded_at is not null, 'a refund must be stamped';
  assert chipin.item_escrow_minor(v_item) = v_escrow - v_c.amount_minor,
    'the refund must leave the bucket escrow';

  -- and it is a debt, not a payment
  assert v_row.refund_settled_at is null, 'a requested refund starts unsettled';
  assert (select count(*) from public.v_refunds_pending where contribution_id = v_c.id) = 1,
    'a requested refund must appear in the queue';

  -- the executor can pick it up, which is the whole point of recording a debt
  perform set_config('request.jwt.claim.role', 'service_role', true);
  assert (select count(*) from public.claim_refunds('test-worker', 10, 60, 3)
           where id = v_c.id) = 1,
    'the refund executor must be able to claim a requested refund';

  -- ------------------------------------------- asking twice is not a refund ---
  begin
    perform public.request_refund(v_c.id, 'again');
    raise exception 'expected a second refund to be refused';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%only a paid contribution%', v_err;

  -- ------------------------------------------ the owner refunds somebody else -
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  v_c2 := public.start_contribution(v_item, 1000, 'key-rr-2');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event(
    'stripe', 'evt_rr_2', v_c2.id, 'pi_rr_2', v_c2.total_charge_minor);

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  v_row := public.request_refund(v_c2.id, 'returning this gift');
  assert v_row.status = 'refunded', 'the owner must be able to refund a backer';

  -- ------------------------------------------------ and nobody else can ask ---
  perform set_config('request.jwt.claim.sub', v_third::text, true);
  begin
    perform public.request_refund(v_c2.id, 'not mine');
    raise exception 'expected a stranger to be refused';
  exception when sqlstate '42501' then
    v_err := sqlerrm;
  end;
  assert v_err like '%only the backer who paid or the owner%', v_err;

  -- nor can anyone at all, signed out
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claim.role', '', true);
  begin
    perform public.request_refund(v_c2.id, 'anonymous');
    raise exception 'expected an anonymous caller to be refused';
  exception when sqlstate '28000' then
    v_err := sqlerrm;
  end;
  assert v_err like '%sign in%', v_err;

  -- ------------------- money promised to a vendor is not on the table ------
  -- a requested disbursement still shows the money in escrow, because it has
  -- not been spent yet, only promised. that is the state a refund has to
  -- refuse, and it is invisible unless a purchase is actually in flight.
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  v_c3 := public.start_contribution(v_item, 1000, 'key-rr-3');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event('stripe', 'evt_rr_3', v_c3.id, 'pi_rr_3', v_c3.total_charge_minor);

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  select id into v_d1 from public.request_disbursement(v_item, 'vendor', 'gmicloud', 100, 'key-rr-d1');

  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  begin
    perform public.request_refund(v_c3.id, 'while in flight');
    raise exception 'expected an in flight purchase to refuse a refund';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%purchase in flight%', v_err;

  -- the promise can be withdrawn, and then the money is the backer's again
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.fail_disbursement(v_d1, 'vendor declined');

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  select * into v_row from public.request_refund(v_c3.id, 'no longer needed');
  assert v_row.status = 'refunded', 'a withdrawn promise must free the money for a refund';

  -- --------------------- money already spent is not the backer's to ask -----
  v_c4 := public.start_contribution(v_item, 1000, 'key-rr-4');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event('stripe', 'evt_rr_4', v_c4.id, 'pi_rr_4', v_c4.total_charge_minor);

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  select id into v_d2 from public.request_disbursement(v_item, 'vendor', 'gmicloud', 100, 'key-rr-d2');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.settle_disbursement(v_d2, 'pi_rr_settled');

  v_esc := chipin.item_escrow_minor(v_item);
  assert v_esc < v_c4.amount_minor,
    format('the fixture needs the bucket to hold less than the refund: holds %s, refund is %s',
           v_esc, v_c4.amount_minor);

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_backer::text, true);
  begin
    perform public.request_refund(v_c4.id, 'too late');
    raise exception 'expected a spent bucket to refuse a refund';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%already spent the money%', v_err;

  perform set_config('request.jwt.claim.role', '', true);
  raise notice 'refund request: all assertions passed';
end $$;
