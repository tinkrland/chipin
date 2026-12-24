-- ============================================================================
-- 1200 :: the edge guard
-- The address limit is the same race-free counter with a different scope, and
-- the scope key is validated because it is attacker-supplied.
-- ============================================================================

do $$
declare
  v_n integer;
  v_err text;
begin
  -- 1. service role only
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  begin
    perform public.consume_ip_limit('203.0.113.9', 'test');
    raise exception 'expected a service-role refusal';
  exception when sqlstate '42501' then null;
  end;

  perform set_config('request.jwt.claim.role', 'service_role', true);

  -- 2. the scope key is validated before it is stored
  begin
    perform public.consume_ip_limit('', 'test');
    raise exception 'expected an empty address to be refused';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%required%', v_err;

  begin
    perform public.consume_ip_limit('not-an-ip', 'test');
    raise exception 'expected a malformed address to be refused';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%malformed%', v_err;

  begin
    perform public.consume_ip_limit(repeat('a', 60), 'test');
    raise exception 'expected an oversized address to be refused';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%too long%', v_err;

  begin
    perform public.consume_ip_limit('203.0.113.9', '');
    raise exception 'expected a missing action to be refused';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%action%', v_err;

  -- 3. the counter counts, then refuses, and 0 is never a success
  assert public.consume_ip_limit('198.51.100.1', 'test', 3) = 1;
  assert public.consume_ip_limit('198.51.100.1', 'test', 3) = 2;
  assert public.consume_ip_limit('198.51.100.1', 'test', 3) = 3;
  assert public.consume_ip_limit('198.51.100.1', 'test', 3) = 0, 'the fourth must be refused';
  assert public.consume_ip_limit('198.51.100.1', 'test', 3) = 0, 'and stay refused';

  -- 4. addresses and actions are independent
  assert public.consume_ip_limit('198.51.100.2', 'test', 3) = 1, 'a different address has its own budget';
  assert public.consume_ip_limit('198.51.100.1', 'other', 3) = 1, 'a different action has its own budget';

  -- 5. IPv6 is an address too
  assert public.consume_ip_limit('2001:db8::1', 'test', 2) = 1;
  assert public.consume_ip_limit('2001:db8::1', 'test', 2) = 2;
  assert public.consume_ip_limit('2001:db8::1', 'test', 2) = 0;

  -- 6. with no explicit max, the setting decides
  update chipin.settings set max_checkout_sessions_per_ip_hour = 2;
  assert public.consume_ip_limit('192.0.2.50', 'stripe_checkout') = 1;
  assert public.consume_ip_limit('192.0.2.50', 'stripe_checkout') = 2;
  assert public.consume_ip_limit('192.0.2.50', 'stripe_checkout') = 0,
    'the default must come from settings, not from a hardcoded number';
  update chipin.settings set max_checkout_sessions_per_ip_hour = 20;

  raise notice 'edge guard: all assertions passed';
end $$;

\echo 'edge guard: all assertions passed'
