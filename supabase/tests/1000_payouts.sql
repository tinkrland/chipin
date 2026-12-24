-- ============================================================================
-- 1000 :: money out
-- The ceiling is the ledger. Nothing here trusts a stored balance.
-- ============================================================================

do $$
declare
  v_proj     uuid := tests.id('project');
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');
  v_avail    bigint;
  v_paid     bigint;
  v_p        public.payouts;
  v_p2       public.payouts;
  v_cid      uuid;
  v_err      text;
  v_n        integer;
  v_acct     text;
  v_c        public.contributions;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', '', true);

  -- The earlier suites leave about $20.50 in the project, under the $25 payout
  -- floor, so fund it properly before testing the floor and the ceiling.
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_c := public.start_contribution(tests.id('item_month'), 1900, 'key-payout-fund-0001');
  assert v_c.amount_minor = 4750, format('expected a $47.50 contribution, got %s', v_c.amount_minor);
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event('stripe', 'evt_payout_fund', v_c.id, 'pi_payout_fund', v_c.total_charge_minor);

  v_avail := chipin.project_available_minor(v_proj);
  assert v_avail > 2500, format('the project should clear the payout floor, got %s', v_avail);

  -- ---------------------------------------------------------- 1. onboarding
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  begin
    perform public.request_payout(v_proj, 2500, 'key-payout-0001');
    raise exception 'expected onboarding to be required';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%onboarding%', format('unexpected error: %s', v_err);

  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.attach_connect_account(v_builder, 'acct_test_123');
  perform public.set_connect_account(v_builder, 'acct_test_123', true, true);
  assert (select connect_payouts_enabled from public.profiles where id = v_builder),
    'the connect mirror should record payouts as enabled';

  -- --------------------------------------------------------------- 2. floor
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  begin
    perform public.request_payout(v_proj, 100, 'key-payout-0002');
    raise exception 'expected the minimum payout floor';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%minimum payout%', format('unexpected error: %s', v_err);

  -- ------------------------------------------------------------ 3. ceiling
  begin
    perform public.request_payout(v_proj, v_avail + 1, 'key-payout-0003');
    raise exception 'expected the ledger balance to bound the request';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%available%', format('unexpected error: %s', v_err);

  -- ------------------------------------------- 4. a request holds the money
  v_p := public.request_payout(v_proj, 2500, 'key-payout-0004');
  assert v_p.status = 'requested';
  assert chipin.project_available_minor(v_proj) = v_avail - 2500,
    'requesting must debit available immediately';
  assert chipin.project_held_minor(v_proj) = 2500,
    'and credit the project holding account';

  -- ------------------------------------------------------- 5. idempotency
  v_p2 := public.request_payout(v_proj, 2500, 'key-payout-0004');
  assert v_p2.id = v_p.id, 'a replayed request returns the same payout';
  assert chipin.project_available_minor(v_proj) = v_avail - 2500,
    'and must not debit twice';

  -- ------------------------------------------------------- 6. owner only
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  begin
    perform public.request_payout(v_proj, 2500, 'key-payout-0005');
    raise exception 'expected an owner-only refusal';
  exception when sqlstate '42501' then null;
  end;
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  -- ------------------------------------------------------ 7. cancellation
  v_p2 := public.cancel_payout(v_p.id);
  assert v_p2.status = 'cancelled';
  assert chipin.project_available_minor(v_proj) = v_avail, 'cancelling returns the money';
  assert chipin.project_held_minor(v_proj) = 0, 'and empties the holding account';

  perform set_config('request.jwt.claim.role', 'service_role', true);
  begin
    perform public.confirm_payout(v_p.id, 'stripe', 'tr_cancelled');
    raise exception 'expected a cancelled payout to be unsettleable';
  exception when sqlstate '22023' then null;
  end;

  -- ------------------------------------------------ 8. claim and settle
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  v_p := public.request_payout(v_proj, 2500, 'key-payout-0006');
  perform set_config('request.jwt.claim.role', 'service_role', true);

  select count(*) into v_n from public.claim_payouts('worker-a', 10, 60) c
  where c.payout_id = v_p.id;
  assert v_n = 1, 'the worker should claim the requested payout';

  select count(*) into v_n from public.claim_payouts('worker-b', 10, 60) c
  where c.payout_id = v_p.id;
  assert v_n = 0, 'a claimed payout must not be handed to a second worker';

  select c.connect_account_id into v_acct from public.claim_payouts('worker-c', 10, 60) c limit 1;
  assert v_acct is null, 'the row is still locked, so nothing new is claimable';

  v_p2 := public.confirm_payout(v_p.id, 'stripe', 'tr_test_123');
  assert v_p2.status = 'paid';
  assert v_p2.provider_transfer_id = 'tr_test_123';
  assert chipin.project_held_minor(v_proj) = 0, 'settling empties the holding account';
  assert chipin.project_available_minor(v_proj) = v_avail - 2500;

  -- -------------------------------------------- 9. settling twice is a bug
  begin
    perform public.confirm_payout(v_p.id, 'stripe', 'tr_test_999');
    raise exception 'expected a paid payout to be unsettleable';
  exception when sqlstate '22023' then null;
  end;

  begin
    perform chipin.post_payout_ledger('payout', v_p.id, v_proj, 'USD', 'double booking',
      'project:' || v_proj::text || ':payouts_pending', 'platform:clearing', 2500);
    raise exception 'expected the ledger to refuse a second settlement leg';
  exception when unique_violation then null;
  end;

  -- --------------------------------------------------- 10. frozen terms
  begin
    update public.payouts set amount_minor = 9999 where id = v_p.id;
    raise exception 'expected payout terms to be frozen';
  exception when sqlstate '23514' then null;
  end;

  begin
    perform public.fail_payout(v_p.id, 'oops');
    raise exception 'expected a paid payout to be unfailable';
  exception when sqlstate '22023' then null;
  end;

  -- ------------------------------- 11. available may go negative, by design
  select coalesce(sum(amount_minor), 0) into v_paid
  from public.contributions where project_id = v_proj and status = 'paid';

  for v_cid in select id from public.contributions
               where project_id = v_proj and status = 'paid'
  loop
    perform public.refund_contribution(v_cid, 'refunded after payout');
  end loop;

  assert chipin.project_available_minor(v_proj) = v_avail - 2500 - v_paid,
    'the balance is exactly contributions minus refunds minus payouts';
  assert chipin.project_available_minor(v_proj) < 0,
    'a refund after a payout must be allowed to overdraw, not clamped';

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  begin
    perform public.request_payout(v_proj, 2500, 'key-payout-0007');
    raise exception 'expected a negative balance to refuse a payout';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%available%', format('unexpected error: %s', v_err);

  -- ------------------------------------------------------ 12. the view
  perform set_config('request.jwt.claim.role', 'service_role', true);
  assert (select paid_out_minor from public.v_project_balance where project_id = v_proj) = 2500,
    'the view should report what actually left the platform';
  assert (select available_minor from public.v_project_balance where project_id = v_proj) < 0;

  raise notice 'payouts: all assertions passed';
end $$;

-- ----------------------------------------------------------------------------
-- RLS: a payout row is visible to its owner and nobody else.
-- ----------------------------------------------------------------------------
select set_config('request.jwt.claim.sub', (select v from tests.ctx where k = 'builder'), false);

set role authenticated;

select case when count(*) >= 1 then 'true' else 'false' end as ok from public.payouts \gset
\if :ok
\else
  \echo 'FAIL: the owner should see their own payouts'
  \set ON_ERROR_STOP on
  select 1/0;
\endif

select set_config('request.jwt.claim.sub', (select v from tests.ctx where k = 'stranger'), false);

select case when count(*) = 0 then 'true' else 'false' end as ok from public.payouts \gset
\if :ok
\else
  \echo 'FAIL: a stranger must not see another builder payouts'
  \set ON_ERROR_STOP on
  select 1/0;
\endif

reset role;
\echo 'payouts: all assertions passed'
