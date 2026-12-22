-- ============================================================================
-- 600 :: Stripe plumbing
-- attach / lookup / expire, plus the expiry rule that protects live checkouts
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_gpu     uuid := tests.id('item_gpu');
  v_month   uuid := tests.id('item_month');
  v_c       public.contributions;
  v_found   public.contributions;
  v_other   public.contributions;
  v_res     record;
  v_count   integer;
  v_err     text;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', tests.id('builder')::text, true);

  select * into v_c from public.contributions where idempotency_key = 'key-gggg-0007';
  assert v_c.status = 'pending', 'fixture drifted: expected a pending guest contribution';
  assert v_c.provider_session_id is null, 'a fresh contribution has no checkout session';

  -- ------------------------------------------------------- attach a session
  v_found := public.attach_provider_session(v_c.id, 'stripe', 'cs_test_abc');
  assert v_found.provider_session_id = 'cs_test_abc';
  assert v_found.provider = 'stripe';

  -- replaying the same attach is a no-op, not an error
  v_found := public.attach_provider_session(v_c.id, 'stripe', 'cs_test_abc');
  assert v_found.id = v_c.id;

  -- a second, different session for the same contribution is refused
  begin
    perform public.attach_provider_session(v_c.id, 'stripe', 'cs_test_zzz');
    raise exception 'expected a different-session refusal';
  exception when unique_violation then null;
  end;

  -- ------------------------------------- a live checkout owns its own expiry
  update public.contributions
     set quote_expires_at = now() - interval '10 minutes'
   where id = v_c.id;

  v_count := public.claim_expired_quotes();
  assert v_count = 0,
    format('a contribution with a live checkout must not be auto-expired (claimed %s)', v_count);
  assert (select status from public.contributions where id = v_c.id) = 'pending';

  -- ------------------------------------------------------- lookup by session
  v_found := public.lookup_contribution('stripe', 'cs_test_abc');
  assert v_found.id = v_c.id, 'lookup by session id must find the contribution';

  v_found := public.lookup_contribution('stripe', 'cs_does_not_exist');
  assert v_found.id is null, 'an unknown session id must return null, not raise';

  begin
    perform public.lookup_contribution('stripe');
    raise exception 'expected a missing-argument rejection';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%session id or a payment reference%', v_err;

  -- ------------------------------------------------------------- capture it
  select * into v_res from public.apply_payment_event(
    'stripe', 'evt_cs_1', v_c.id, 'pi_test_123', v_c.amount_minor
  );
  assert v_res.applied, 'the captured payment must apply';
  assert v_res.contribution_status = 'paid';

  -- the payment intent becomes the refund handle
  v_found := public.lookup_contribution('stripe', null, 'pi_test_123');
  assert v_found.id = v_c.id, 'lookup by payment reference must work after capture';
  assert v_found.provider_session_id = 'cs_test_abc', 'and the session id survives';

  -- progress moved
  assert chipin.qty_funded(v_month) = 500;

  -- a paid contribution cannot take another session
  begin
    perform public.attach_provider_session(v_c.id, 'stripe', 'cs_test_new');
    raise exception 'expected a paid-contribution refusal';
  exception when sqlstate '22023' then null;
  end;

  -- ------------------------------- one session can never serve two rows
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  v_other := public.start_contribution(v_gpu, 1000, 'key-hhhh-0010');
  perform set_config('request.jwt.claim.role', 'service_role', true);

  begin
    perform public.attach_provider_session(v_other.id, 'stripe', 'cs_test_abc');
    raise exception 'expected a duplicate-session rejection';
  exception when unique_violation then null;
  end;

  -- --------------------------------------------------- expire a checkout
  select * into v_res from public.expire_contribution(
    'stripe', 'evt_cs_expired', v_other.id, 'checkout_expired'
  );
  assert v_res.applied, 'an abandoned checkout must expire';
  assert v_res.contribution_status = 'expired';
  assert (select failure_code from public.contributions where id = v_other.id) = 'checkout_expired';

  select * into v_res from public.expire_contribution(
    'stripe', 'evt_cs_expired', v_other.id, 'checkout_expired'
  );
  assert not v_res.applied, 'a replayed expiry event must not apply twice';
  assert v_res.reason = 'duplicate_event';

  -- ----------------------------- unattached quotes still expire normally
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  v_other := public.start_contribution(v_gpu, 1000, 'key-iiii-0011');
  perform set_config('request.jwt.claim.role', 'service_role', true);

  update public.contributions
     set quote_expires_at = now() - interval '1 minute'
   where id = v_other.id;

  assert public.claim_expired_quotes() = 1, 'a quote with no checkout still expires';
  assert (select status from public.contributions where id = v_other.id) = 'expired';

  -- ------------------------------------- the session id is set exactly once
  begin
    update public.contributions set provider_session_id = 'cs_hijacked' where id = v_c.id;
    raise exception 'expected the immutability guard to fire';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%set once%', v_err;

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  raise notice 'stripe plumbing: all assertions passed';
end $$;
