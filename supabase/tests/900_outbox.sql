-- ============================================================================
-- 900 :: the outbox
-- routing, exclusive claims, the retry ladder, dead letters, and the checkout
-- hold clock that closes the griefing gap left by 0012.
-- ============================================================================

do $$
declare
  v_agg      uuid := gen_random_uuid();
  v_n        integer;
  v_claimed  integer;
  v_loops    integer := 0;
  v_status   text;
  v_res      boolean;
  v_d        record;
  v_c        public.contributions;
  v_before   bigint;
  v_after    bigint;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', '', true);

  -- ---------------------------------------------------------------- 0. drain
  -- Earlier suites emitted real events. Clear the queue so the assertions below
  -- measure this suite and not the last eight.
  loop
    v_claimed := 0;
    for v_d in select * from public.claim_outbox('drainer', 200, 60, null) loop
      v_claimed := v_claimed + 1;
      perform public.complete_outbox(v_d.delivery_id, 'drainer');
    end loop;
    exit when v_claimed = 0;
    v_loops := v_loops + 1;
    exit when v_loops > 50;
  end loop;

  select count(*) into v_n from chipin.outbox_deliveries where status = 'pending';
  assert v_n = 0, format('expected an empty queue after draining, %s left', v_n);

  -- ------------------------------------------------------- 1. routing fan-out
  perform chipin.emit_event('item.funded', 'item', v_agg, '{"qty":1}'::jsonb);
  select count(*) into v_n
  from chipin.outbox_deliveries d
  join chipin.domain_events e on e.id = d.event_id
  where e.aggregate_id = v_agg;
  assert v_n = 3, format('item.funded routes to email, discord and analytics, got %s', v_n);

  perform chipin.emit_event('contribution.pending', 'contribution', v_agg);
  select count(*) into v_n
  from chipin.outbox_deliveries d
  join chipin.domain_events e on e.id = d.event_id
  where e.aggregate_id = v_agg;
  assert v_n = 4, format('contribution.pending adds analytics only, got %s', v_n);

  -- an unrouted type is still a recorded fact, it just has no audience
  perform chipin.emit_event('nothing.listens', 'thing', v_agg);
  select count(*) into v_n
  from chipin.outbox_deliveries d
  join chipin.domain_events e on e.id = d.event_id
  where e.aggregate_id = v_agg;
  assert v_n = 4, 'an unrouted event must not create deliveries';
  assert (select count(*) from chipin.domain_events where aggregate_id = v_agg) = 3,
    'all three events must still be in the log';

  -- --------------------------------------------------- 2. claiming is scoped
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  begin
    perform public.claim_outbox('intruder', 10, 60, null);
    raise exception 'expected a service-role refusal';
  exception when sqlstate '42501' then null;
  end;
  perform set_config('request.jwt.claim.role', 'service_role', true);

  -- a worker only takes the channels it can serve
  select count(*) into v_n
  from public.claim_outbox('w-email', 50, 60, array['email']) d
  where d.aggregate_id = v_agg;
  assert v_n = 1, format('the email worker should see exactly one delivery, got %s', v_n);

  for v_d in select * from public.claim_outbox('w-discord', 50, 60, array['discord']) loop
    assert v_d.channel = 'discord';
    assert v_d.event_type = 'item.funded';
    perform public.complete_outbox(v_d.delivery_id, 'w-discord');
  end loop;

  for v_d in select * from public.claim_outbox('w-ana', 50, 60, array['analytics']) loop
    assert v_d.channel = 'analytics';
    perform public.complete_outbox(v_d.delivery_id, 'w-ana');
  end loop;

  -- ------------------------------------------------------- 3. claim is a lock
  perform chipin.emit_event('contribution.failed', 'contribution', v_agg);
  select * into v_d from public.claim_outbox('worker-a', 1, 60, array['email']);
  assert v_d.delivery_id is not null, 'worker-a should get the failed-contribution email';
  assert v_d.attempts = 1, 'claiming counts an attempt';

  select count(*) into v_n
  from public.claim_outbox('worker-b', 10, 60, array['email']) d
  where d.aggregate_id = v_agg;
  assert v_n = 0, 'a claimed delivery must never be handed to a second worker';

  assert not public.complete_outbox(v_d.delivery_id, 'worker-b'),
    'only the claim holder may complete a delivery';
  assert public.complete_outbox(v_d.delivery_id, 'worker-a'),
    'the claim holder must be able to complete';
  assert not public.complete_outbox(v_d.delivery_id, 'worker-a'),
    'completing twice must be a no-op';

  -- ------------------------------------------------------- 4. retry and death
  perform chipin.emit_event('contribution.failed', 'contribution', v_agg);
  select * into v_d from public.claim_outbox('worker-a', 1, 60, array['email']);
  assert v_d.delivery_id is not null;

  v_status := public.fail_outbox(v_d.delivery_id, 'worker-a', 'smtp rejected the recipient');
  assert v_status = 'pending', format('a first failure should schedule a retry, got %s', v_status);
  assert (select next_attempt_at > now() + interval '20 seconds'
          from chipin.outbox_deliveries where id = v_d.delivery_id),
    'a failed delivery must be pushed into the future';
  assert (select last_error from chipin.outbox_deliveries where id = v_d.delivery_id)
         = 'smtp rejected the recipient';

  select count(*) into v_n
  from public.claim_outbox('worker-a', 10, 60, array['email']) d
  where d.delivery_id = v_d.delivery_id;
  assert v_n = 0, 'a backed-off delivery must not be claimable yet';

  -- burn the attempts and confirm it lands in the dead letter
  update chipin.outbox_deliveries set attempts = 7, next_attempt_at = now()
  where id = v_d.delivery_id;

  select * into v_d from public.claim_outbox('worker-a', 1, 60, array['email']);
  assert v_d.attempts = 8, format('claiming should reach attempt 8, got %s', v_d.attempts);
  v_status := public.fail_outbox(v_d.delivery_id, 'worker-a', 'still no', 8);
  assert v_status = 'dead', format('the eighth failure should dead-letter, got %s', v_status);

  select count(*) into v_n
  from public.claim_outbox('worker-a', 10, 60, array['email']) d
  where d.delivery_id = v_d.delivery_id;
  assert v_n = 0, 'a dead delivery must never be claimed again';

  -- --------------------------------------------------------- 5. the ladder
  assert chipin.backoff_seconds(1) = 30,   format('attempt 1 -> 30s, got %s', chipin.backoff_seconds(1));
  assert chipin.backoff_seconds(2) = 60,   format('attempt 2 -> 60s, got %s', chipin.backoff_seconds(2));
  assert chipin.backoff_seconds(3) = 120,  format('attempt 3 -> 2m, got %s', chipin.backoff_seconds(3));
  assert chipin.backoff_seconds(8) = 3600, format('attempt 8 caps at an hour, got %s', chipin.backoff_seconds(8));
  assert chipin.backoff_seconds(99) = 3600, 'the ladder must stay capped';

  -- ------------------------------------------------------------- 6. health
  select coalesce(sum(deliveries), 0) into v_n from chipin.v_outbox_health;
  assert v_n = (select count(*) from chipin.outbox_deliveries),
    'the health view must account for every delivery';

  -- ------------------------------------------------- 7. the checkout hold
  v_before := chipin.qty_reserved(tests.id('item_month'));

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', tests.id('builder')::text, true);
  v_c := public.start_contribution(tests.id('item_month'), 80, 'key-zzzz-0050');

  perform set_config('request.jwt.claim.role', 'service_role', true);
  v_c := public.attach_provider_session(v_c.id, 'stripe', 'cs_hold_test');
  assert v_c.session_attached_at is not null, 'attaching must start the hold clock';
  assert chipin.qty_reserved(tests.id('item_month')) = v_before + 80,
    'a live checkout must hold its units';

  select count(*) into v_n from public.quotes_needing_session_expiry(50) q
  where q.contribution_id = v_c.id;
  assert v_n = 0, 'a fresh hold must not be expired';

  -- the guard owns the clock, so drop it for this one statement
  execute 'alter table public.contributions disable trigger contributions_immutable_guard';
  update public.contributions
     set session_attached_at = now() - interval '3 hours'
   where id = v_c.id;
  execute 'alter table public.contributions enable trigger contributions_immutable_guard';

  select count(*) into v_n from public.quotes_needing_session_expiry(50) q
  where q.contribution_id = v_c.id;
  assert v_n = 1, 'a hold past max_checkout_hold_minutes must be returned';

  perform public.expire_contribution('stripe', 'worker:expire:cs_hold_test', v_c.id,
                                     'checkout_hold_expired');
  assert (select status from public.contributions where id = v_c.id) = 'expired',
    'the worker must be able to expire a lapsed checkout';

  v_after := chipin.qty_reserved(tests.id('item_month'));
  assert v_after = v_before, format('expiring must release the hold: %s -> %s', v_before, v_after);

  -- ------------------------------------------------- 8. the clock is frozen
  begin
    update public.contributions set session_attached_at = now() where id = v_c.id;
    raise exception 'expected the hold clock to be frozen';
  exception when sqlstate '23514' then null;
  end;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  begin
    perform public.quotes_needing_session_expiry(10);
    raise exception 'expected a service-role refusal on the expiry list';
  exception when sqlstate '42501' then null;
  end;

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);

  raise notice 'outbox: all assertions passed';
end $$;
