-- ============================================================================
-- 800 :: abuse limits on quote creation
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_gpu     uuid := tests.id('item_gpu');
  v_month   uuid := tests.id('item_month');
  v_c       public.contributions;
  v_c1      public.contributions;
  v_c2      public.contributions;
  v_err     text;
  v_n       integer;
begin
  -- ============================================ 1. the counter is atomic-ish
  perform set_config('request.jwt.claim.role', 'service_role', true);

  assert chipin.consume_rate_limit('unit-a', 'act', 3, 3600) = 1;
  assert chipin.consume_rate_limit('unit-a', 'act', 3, 3600) = 2;
  assert chipin.consume_rate_limit('unit-a', 'act', 3, 3600) = 3;
  assert chipin.consume_rate_limit('unit-a', 'act', 3, 3600) = 0,
    'the fourth call must be denied';
  assert chipin.consume_rate_limit('unit-a', 'act', 3, 3600) = 0,
    'a denied call must not extend the allowance';

  -- scopes do not share a bucket
  assert chipin.consume_rate_limit('unit-b', 'act', 3, 3600) = 1,
    'a different scope gets its own allowance';
  -- actions do not share a bucket
  assert chipin.consume_rate_limit('unit-a', 'other', 3, 3600) = 1,
    'a different action gets its own allowance';

  -- ================================= 2. open quotes are capped per item
  -- guest abuse limits still bind, but guests now arrive through the gateway
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', '', true);

  v_c1 := public.start_contribution_for(null, v_month, 80, 'key-vvvv-0040', null, false, 'cap@example.com');
  v_c2 := public.start_contribution_for(null, v_month, 80, 'key-wwww-0041', null, false, 'cap@example.com');
  assert v_c1.status = 'pending' and v_c2.status = 'pending';

  -- two is the default allowance, so a third hold on the same item is refused
  begin
    perform public.start_contribution_for(null, v_month, 80, 'key-xxxx-0042', null, false, 'cap@example.com');
    raise exception 'expected an open-quote rejection';
  exception when sqlstate '53400' then
    v_err := sqlerrm;
  end;
  assert v_err like '%too many open checkouts%', format('unexpected error: %s', v_err);

  -- a different backer is unaffected: the cap is per identity, not per item
  v_c := public.start_contribution_for(null, v_month, 80, 'key-yyyy-0043', null, false, 'other@example.com');
  assert v_c.status = 'pending';

  -- finishing one frees a slot
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.record_payment_failure('stripe', 'evt_cap_abandon', v_c1.id, 'abandoned');

  perform set_config('request.jwt.claim.role', 'service_role', true);
  v_c := public.start_contribution_for(null, v_month, 80, 'key-zzzz-0044', null, false, 'cap@example.com');
  assert v_c.status = 'pending', 'abandoning a checkout must free its slot';

  -- ===================================== 3. the hourly allowance is enforced
  perform set_config('request.jwt.claim.role', 'service_role', true);
  update chipin.settings
     set max_open_quotes_per_item = 50,
         max_quotes_per_hour = 3;

  perform set_config('request.jwt.claim.role', 'service_role', true);
  v_c1 := public.start_contribution_for(null, v_month, 80, 'key-rate-0001', null, false, 'rate@example.com');
  perform public.start_contribution_for(null, v_month, 80, 'key-rate-0002', null, false, 'rate@example.com');
  perform public.start_contribution_for(null, v_month, 80, 'key-rate-0003', null, false, 'rate@example.com');

  begin
    perform public.start_contribution_for(null, v_month, 80, 'key-rate-0004', null, false, 'rate@example.com');
    raise exception 'expected an hourly rate rejection';
  exception when sqlstate '53400' then
    v_err := sqlerrm;
  end;
  assert v_err like '%too many contribution attempts%', format('unexpected error: %s', v_err);

  -- a retry of a request that already succeeded is not a new attempt: the
  -- idempotency lookup runs before any limit, so the backer who refreshes the
  -- page at the end of the hour is not locked out of their own quote.
  v_c := public.start_contribution_for(null, v_month, 80, 'key-rate-0001', null, false, 'rate@example.com');
  assert v_c.id = v_c1.id, 'replaying a key must return the original row, not burn allowance';

  -- and that retry really did not consume: still at the limit
  begin
    perform public.start_contribution_for(null, v_month, 80, 'key-rate-0005', null, false, 'rate@example.com');
    raise exception 'expected the allowance to still be exhausted';
  exception when sqlstate '53400' then
    v_err := sqlerrm;
  end;
  assert v_err like '%too many contribution attempts%', 'a replay must not extend the allowance';

  -- a fresh identity is unaffected
  v_c := public.start_contribution_for(null, v_month, 80, 'key-rate-0006', null, false, 'fresh@example.com');
  assert v_c.status = 'pending';

  -- ============================================= 4. housekeeping has a floor
  perform set_config('request.jwt.claim.role', 'service_role', true);

  insert into chipin.rate_limits (scope, action, window_start, used)
  values ('stale-scope', 'act', now() - interval '3 days', 5);

  v_n := public.prune_rate_limits();
  assert v_n >= 1, 'the stale bucket must be collected';
  assert not exists (select 1 from chipin.rate_limits where scope = 'stale-scope'),
    'and it must be gone';
  assert exists (select 1 from chipin.rate_limits where scope = 'unit-a'),
    'recent buckets must survive';

  begin
    perform public.prune_rate_limits('10 minutes');
    raise exception 'expected a keep-window rejection';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%at least one hour%', format('unexpected error: %s', v_err);

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  begin
    perform public.prune_rate_limits();
    raise exception 'expected a service-role rejection';
  exception when sqlstate '42501' then
    v_err := sqlerrm;
  end;
  assert v_err like '%service role%', format('unexpected error: %s', v_err);

  -- ============================ 5. limits do not leak into the money path
  -- A denied quote must not have reserved anything or written a row.
  perform set_config('request.jwt.claim.role', 'service_role', true);
  assert not exists (
    select 1 from public.contributions where idempotency_key = 'key-rate-0004'
  ), 'a rejected attempt must leave no row behind';

  -- and the reservation invariant still holds for everything that did land
  assert not exists (select 1 from chipin.v_overfunded_items),
    'no item may be funded past its target';

  -- restore the defaults so the final state is the documented one
  update chipin.settings
     set max_open_quotes_per_item = 2,
         max_quotes_per_hour = 60;

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  raise notice 'abuse limits: all assertions passed';
end $$;
