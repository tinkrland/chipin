-- ============================================================================
-- 1000 :: payouts are retired
-- ----------------------------------------------------------------------------
-- this suite used to prove that money could leave the project as cash. 0024
-- reversed that on purpose: money leaves per item, through request_disbursement,
-- and only to the destination its route allows. the tests for the replacement
-- live in 1900_escrow.sql.
--
-- what is left to prove here is that the old door is actually shut, and that the
-- worker-facing functions cannot be reached around it. the suite also leaves the
-- builder payouts-enabled, which 1100_connect reads.
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_proj     uuid := tests.id('project');
  v_builder  uuid := tests.id('builder');
  v_err      text;
  v_n        integer;
  v_claimed  integer;
begin
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  -- ------------------------------------------ 1. the owner cannot withdraw --
  begin
    perform public.request_payout(v_proj, 2500, 'key-retired-0001');
    raise exception 'expected the owner to be refused';
  exception when sqlstate '0A000' then v_err := sqlerrm;
  end;
  assert v_err like '%retired%', format('unexpected error: %s', v_err);
  assert v_err like '%request_disbursement%', 'the refusal must name the way forward';

  -- ------------------------------- 2. nor can the service role go around it --
  -- the edge functions run as the service role, so if the refusal only bound
  -- signed-in callers the worker could still drain a project as cash.
  perform set_config('request.jwt.claim.role', 'service_role', true);
  begin
    perform public.request_payout(v_proj, 2500, 'key-retired-0002');
    raise exception 'expected the service role to be refused too';
  exception when sqlstate '0A000' then v_err := sqlerrm;
  end;
  assert v_err like '%retired%', format('unexpected error: %s', v_err);

  -- ------------------------------------------------- 3. and nothing appears --
  select count(*) into v_n from public.payouts where project_id = v_proj;
  assert v_n = 0, format('a refused request must leave no payout row, found %s', v_n);

  -- ------------------------------- 4. so the worker has nothing to claim ----
  select count(*) into v_claimed from public.claim_payouts('worker-test', 10, 300);
  assert v_claimed = 0, format('the worker claimed %s payouts that cannot exist', v_claimed);

  -- ---------------------------- 5. the remaining functions still guard -----
  begin
    perform public.settle_disbursement('00000000-0000-0000-0000-000000000000');
    raise exception 'expected an unknown disbursement to be refused';
  exception when sqlstate 'P0002' then null;
  end;

  begin
    perform public.fail_disbursement('00000000-0000-0000-0000-000000000000');
    raise exception 'expected an unknown disbursement to be refused';
  exception when sqlstate 'P0002' then null;
  end;

  -- ------------------------------------- 6. leave the builder payable ------
  -- 1100_connect asserts can_receive_payouts and the reimbursement gate reads
  -- the same flag, so this setup has to survive the suite.
  perform public.attach_connect_account(v_builder, 'acct_test_123');
  perform public.set_connect_account(v_builder, 'acct_test_123', true, true);

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);

  raise notice 'payouts retired: all assertions passed';
end $$;
