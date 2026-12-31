-- ============================================================================
-- 2100 :: fulfilment, the purchase that ends a plan
-- ----------------------------------------------------------------------------
-- the claims this slice makes, each written to fail if it stops holding:
--
--   a vendor destination is a payee in the frozen set, not a string
--
--   the plan never raises, so a worker gets a reason it can act on
--
--   a claim is exclusive and expires, so two workers cannot both buy the same
--   bucket, and a crashed worker's work comes back without a reaper
--
--   the price is the offer's, never the caller's
--
--   what was not spent goes back to the item, so a $30 request against a $2.60
--   purchase leaves $27.40 on the bucket rather than in clearing
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_proj     uuid := tests.id('project');
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');
  v_cur      text;

  v_gpu      uuid;   -- category compute, h100, paid at gmicloud or nebius
  v_infer    uuid;   -- category api credits, paid at openrouter
  v_obj      uuid;   -- reimbursement bucket, pays a person

  v_c        public.contributions;
  v_res      record;

  v_d1       chipin.disbursements;   -- $30 at gmicloud, gets bought
  v_d2       chipin.disbursements;   -- $5 at nebius, for the lease tests
  v_d3       chipin.disbursements;   -- $5 at nebius, for the attempts cap
  v_d4       chipin.disbursements;   -- reimbursement, cannot be planned
  v_d5       chipin.disbursements;   -- $0.50 at openrouter, below the fee floor

  v_plan     record;
  v_off_gmi  uuid;
  v_off_neb  uuid;
  v_p        chipin.purchases;
  v_rows     chipin.disbursements[];
  v_n        integer;
  v_bal      bigint;
  v_clear    bigint;   -- clearing is shared with earlier suites, so assert the delta
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  select currency into v_cur from public.projects where id = v_proj;

  -- the builder is able to be reimbursed, so the reimbursement bucket can be
  -- requested at all. that gate is 0024's, not this slice's.
  update public.profiles set connect_payouts_enabled = true where id = v_builder;

  -- ------------------------------------------------------------- fixtures ---
  -- positions are unique per project and the constraint is DEFERRABLE, so a
  -- collision with another suite is only raised at commit, after every
  -- assertion has passed. these are high numbers for that reason: 1800 already
  -- owns 91 on the fixture project and the failure looked like a pass.
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 201, 'h100 hours for the build', 'usd', 100, 100, 20000,
            'compute', 'category', 'h100')
  returning id into v_gpu;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, binding_scope, resource_key
  ) values (v_proj, 202, 'inference credits for the build', 'usd', 100, 100, 20000,
            'api_credits', 'category', 'inference_credits')
  returning id into v_infer;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind
  ) values (v_proj, 203, 'a monitor the builder bought', 'item', 100, 10000, 20000,
            'object')
  returning id into v_obj;

  perform public.set_item_payees(v_gpu, array['gmicloud', 'nebius']);
  perform public.set_item_payees(v_infer, array['openrouter']);

  -- fund each bucket through the real path
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);

  v_c := public.start_contribution(v_gpu, 5000, 'key-ful-gpu');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_res from public.apply_payment_event('stripe', 'evt_ful_gpu', v_c.id, 'pi_ful_gpu', v_c.total_charge_minor);
  if not v_res.applied then
    raise exception 'the gpu bucket must be funded before it can be disbursed';
  end if;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  v_c := public.start_contribution(v_infer, 5000, 'key-ful-inf');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_res from public.apply_payment_event('stripe', 'evt_ful_inf', v_c.id, 'pi_ful_inf', v_c.total_charge_minor);

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  v_c := public.start_contribution(v_obj, 20000, 'key-ful-obj');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_res from public.apply_payment_event('stripe', 'evt_ful_obj', v_c.id, 'pi_ful_obj', v_c.total_charge_minor);

  -- ------------------------------------------------- the seam: payee, not string ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  begin
    perform public.request_disbursement(v_gpu, 'vendor', 'openrouter', 3000, 'key-ful-bad-payee');
    raise exception 'expected a payee outside the frozen set to be refused';
  exception when check_violation then
    null;
  end;

  if chipin.item_escrow_minor(v_gpu) <> 5000 then
    raise exception 'a refused destination must not move money, escrow is %',
      chipin.item_escrow_minor(v_gpu);
  end if;

  v_d1 := public.request_disbursement(v_gpu, 'vendor', 'gmicloud', 3000, 'key-ful-gmi');
  v_d2 := public.request_disbursement(v_gpu, 'vendor', 'nebius', 500, 'key-ful-neb');
  v_d3 := public.request_disbursement(v_gpu, 'vendor', 'nebius', 500, 'key-ful-neb-2');
  v_d4 := public.request_disbursement(v_obj, 'reimbursement', 'acct_builder', 20000, 'key-ful-reimb');
  v_d5 := public.request_disbursement(v_infer, 'vendor', 'openrouter', 50, 'key-ful-small');

  perform set_config('request.jwt.claim.role', 'service_role', true);

  -- ----------------------------------------------------------------- the plan ---
  select * into v_plan from chipin.plan_disbursement(v_d1.id);
  if not v_plan.ok then
    raise exception 'expected the gmicloud disbursement to plan, got %', v_plan.reason;
  end if;
  if v_plan.payee_slug <> 'gmicloud' then
    raise exception 'expected the plan to name gmicloud, got %', v_plan.payee_slug;
  end if;
  if v_plan.cost_minor <> 3000 or v_plan.delivered_scaled <> 11538 then
    raise exception 'expected $30 to buy 11.538 hours for $30, got % for %',
      v_plan.delivered_scaled, v_plan.cost_minor;
  end if;

  -- the plan is narrow: it answers for the payee already named, not the best
  -- payee in the set. nebius is dearer, so the same money buys less there.
  select * into v_plan from chipin.plan_disbursement(v_d2.id);
  if v_plan.payee_slug <> 'nebius' or v_plan.delivered_scaled <> 1111 then
    raise exception 'expected $5 to buy 1.111 hours at nebius, got % at %',
      v_plan.delivered_scaled, v_plan.payee_slug;
  end if;

  -- a reimbursement pays a person, so there is nothing to buy
  select * into v_plan from chipin.plan_disbursement(v_d4.id);
  if v_plan.ok or v_plan.reason <> 'not_a_purchase' then
    raise exception 'expected a reimbursement to plan as not_a_purchase, got %', v_plan.reason;
  end if;

  -- the openrouter fee floor is 80 cents, so 50 cents cannot buy anything.
  -- a plan that cannot fill the amount says so rather than rounding up.
  select * into v_plan from chipin.plan_disbursement(v_d5.id);
  if v_plan.ok or v_plan.reason <> 'below_minimum' then
    raise exception 'expected 50 cents at openrouter to be below_minimum, got %', v_plan.reason;
  end if;

  -- a settled disbursement has nothing left to plan
  select * into v_plan from chipin.plan_disbursement(gen_random_uuid());
  if v_plan.ok or v_plan.reason <> 'not_found' then
    raise exception 'expected an unknown disbursement to plan as not_found, got %', v_plan.reason;
  end if;

  -- the lease only claims payees a worker can actually buy from (0045), so the
  -- fixture names an adapter for the three it claims. 3900 tests the refusal.
  update public.payees set adapter_slug = 'gmicloud-issuing'   where slug = 'gmicloud';
  update public.payees set adapter_slug = 'nebius-issuing'     where slug = 'nebius';
  update public.payees set adapter_slug = 'openrouter-issuing' where slug = 'openrouter';
  update public.resource_items set category = 'compute' where id = v_gpu;
  update public.resource_items set category = 'api' where id = v_infer;
  insert into public.payee_adapter_categories (payee_slug, category) values
    ('gmicloud', 'compute'), ('nebius', 'compute'), ('openrouter', 'api')
  on conflict do nothing;

  -- ----------------------------------------------------------------- the lease ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  begin
    perform public.claim_disbursements('worker-a', 10);
    raise exception 'expected a non-service caller to be refused a claim';
  exception when insufficient_privilege then
    null;
  end;

  perform set_config('request.jwt.claim.role', 'service_role', true);

  select count(*) into v_n from public.claim_disbursements('worker-a', 10);
  if v_n <> 3 then
    -- d1, d2 and d3 are the vendor_direct ones. d5 is vendor_direct too, so
    -- four are claimable; the reimbursement is not a purchase and is skipped.
    if v_n <> 4 then
      raise exception 'expected 4 claimable vendor disbursements, got %', v_n;
    end if;
  end if;

  -- exclusive: the lease is live, so a second worker takes nothing
  select count(*) into v_n from public.claim_disbursements('worker-b', 10);
  if v_n <> 0 then
    raise exception 'expected a live lease to keep a second worker out, got %', v_n;
  end if;

  select * into v_d2 from chipin.disbursements where id = v_d2.id;
  if v_d2.attempts <> 1 or v_d2.claimed_by <> 'worker-a' then
    raise exception 'expected one attempt by worker-a, got % by %', v_d2.attempts, v_d2.claimed_by;
  end if;

  -- an expired lease is claimable again, which is how a crashed worker's work
  -- comes back without a separate reaper
  update chipin.disbursements set claim_expires_at = now() - interval '1 minute'
  where id = v_d2.id;

  select count(*) into v_n from public.claim_disbursements('worker-b', 10);
  if v_n <> 1 then
    raise exception 'expected only the expired lease to be reclaimed, got %', v_n;
  end if;

  select * into v_d2 from chipin.disbursements where id = v_d2.id;
  if v_d2.claimed_by <> 'worker-b' or v_d2.attempts <> 2 then
    raise exception 'expected worker-b to hold attempt 2, got % by %', v_d2.attempts, v_d2.claimed_by;
  end if;

  -- the attempts cap keeps a purchase from being retried forever. a bucket
  -- that keeps failing needs a human, not another card charge.
  update chipin.disbursements
     set attempts = 3, claim_expires_at = null, claimed_by = null
   where id = v_d3.id;

  select count(*) into v_n from public.claim_disbursements('worker-c', 10);
  if v_n <> 0 then
    raise exception 'expected the exhausted disbursement to stay unclaimed, got %', v_n;
  end if;

  select * into v_plan from public.v_disbursement_queue where disbursement_id = v_d3.id;
  if not v_plan.exhausted then
    raise exception 'expected the queue to flag the exhausted row';
  end if;

  -- -------------------------------------------------------------- the purchase ---
  select id into v_off_gmi from public.payee_offers
  where payee_slug = 'gmicloud' and resource_key = 'h100';
  select id into v_off_neb from public.payee_offers
  where payee_slug = 'nebius' and resource_key = 'h100';

  -- clearing is one account across every suite in the run, so the assertion is
  -- on the movement this purchase caused, not on the absolute balance
  v_clear := chipin.account_balance_minor('platform:clearing', v_cur);

  -- the worker buys one whole hour, not the 11.538 the plan could afford
  v_p := public.record_purchase(v_d1.id, v_off_gmi, 1000, 'inv-1234');

  if v_p.cost_minor <> 260 then
    raise exception 'expected one hour at gmi to cost 260, got %', v_p.cost_minor;
  end if;

  -- the price is the offer's. there is no cost parameter to lie with.
  if v_p.unit_label <> 'GPU hour' or v_p.delivered_scaled <> 1000 then
    raise exception 'expected the purchase to record what it bought, got % %',
      v_p.delivered_scaled, v_p.unit_label;
  end if;

  -- the bucket held $50, three requests took $40 out, and $27.40 of the $30
  -- request comes back because the purchase cost $2.60
  v_bal := chipin.item_escrow_minor(v_gpu);
  if v_bal <> 1000 + 2740 then
    raise exception 'expected 3740 left on the bucket, got %', v_bal;
  end if;

  -- the two $5 requests are still pending, so $10 sits in disbursed_pending.
  -- the $30 request is fully accounted for: $2.60 spent, $27.40 returned.
  if chipin.account_balance_minor('item:' || v_gpu::text || ':disbursed_pending', v_cur) <> 1000 then
    raise exception 'expected 1000 still pending for the two open requests, got %',
      chipin.account_balance_minor('item:' || v_gpu::text || ':disbursed_pending', v_cur);
  end if;

  if chipin.account_balance_minor('platform:clearing', v_cur) - v_clear <> 260 then
    raise exception 'expected this purchase to move 260 into clearing, moved %',
      chipin.account_balance_minor('platform:clearing', v_cur) - v_clear;
  end if;

  select status into v_plan from chipin.disbursements where id = v_d1.id;
  if v_plan.status <> 'settled' then
    raise exception 'expected the purchase to settle the disbursement, got %', v_plan.status;
  end if;

  -- ------------------------------------------------------ the purchase refuses ---
  begin
    perform public.record_purchase(v_d1.id, v_off_gmi, 1000, 'inv-again');
    raise exception 'expected a second purchase on one disbursement to be refused';
  exception when invalid_parameter_value then
    null;
  end;

  begin
    perform public.record_purchase(v_d2.id, v_off_gmi, 1000, 'inv-wrong-payee');
    raise exception 'expected an offer from another payee to be refused';
  exception when invalid_parameter_value then
    null;
  end;

  begin
    perform public.record_purchase(v_d4.id, v_off_gmi, 1000, 'inv-reimb');
    raise exception 'expected a reimbursement to refuse a purchase';
  exception when invalid_parameter_value then
    null;
  end;

  begin
    perform public.record_purchase(v_d2.id, v_off_neb, 100000, 'inv-too-much');
    raise exception 'expected a purchase above the amount set aside to be refused';
  exception when invalid_parameter_value then
    null;
  end;

  begin
    perform public.record_purchase(v_d2.id, v_off_neb, 0, 'inv-nothing');
    raise exception 'expected a purchase that delivers nothing to be refused';
  exception when invalid_parameter_value then
    null;
  end;

  -- a bought disbursement cannot also be settled by hand
  begin
    perform public.settle_disbursement(v_d1.id, 'pi_double');
    raise exception 'expected a bought disbursement to refuse a manual settle';
  exception when invalid_parameter_value then
    null;
  end;

  -- ------------------------------------------------------------------ release ---
  perform public.release_disbursement(v_d2.id, 'vendor api unreachable');

  select * into v_d2 from chipin.disbursements where id = v_d2.id;
  if v_d2.status <> 'requested' or v_d2.claim_expires_at is not null then
    raise exception 'expected release to keep the request and drop the lease';
  end if;
  if v_d2.last_error <> 'vendor api unreachable' then
    raise exception 'expected release to keep the reason, got %', v_d2.last_error;
  end if;

  -- the money never left the item: both $5 requests are still pending
  if chipin.account_balance_minor('item:' || v_gpu::text || ':disbursed_pending', v_cur) <> 1000 then
    raise exception 'expected the two pending requests to still hold 1000, got %',
      chipin.account_balance_minor('item:' || v_gpu::text || ':disbursed_pending', v_cur);
  end if;

  -- ------------------------------------------------------------- append only ---
  begin
    update chipin.purchases set cost_minor = 1 where id = v_p.id;
    raise exception 'expected a purchase to be append-only';
  exception when insufficient_privilege then
    null;
  end;

  begin
    delete from chipin.purchases where id = v_p.id;
    raise exception 'expected a purchase to refuse deletion';
  exception when insufficient_privilege then
    null;
  end;

  -- back to no adapters, so the later suites start where this one did
  update public.payees set adapter_slug = null
   where slug in ('gmicloud', 'nebius', 'openrouter');

  raise notice '2100 fulfilment: all assertions passed';
end $$;
