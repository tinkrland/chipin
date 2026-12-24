-- ============================================================================
-- 300 :: the funding lifecycle, including every replay and mismatch path
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_gpu     uuid := tests.id('item_gpu');
  v_month   uuid := tests.id('item_month');
  v_builder uuid := tests.id('builder');
  v_c1      public.contributions;
  v_c2      public.contributions;
  v_c3      public.contributions;
  v_again   public.contributions;
  v_res     record;
  v_count   integer;
  v_err     text;
begin
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  -- ------------------------------------------------- 1. quote-then-capture
  v_c1 := public.start_contribution(v_gpu, 2000, 'key-aaaa-0001', 'go go go');
  assert v_c1.status = 'pending', 'a new contribution starts pending';
  assert v_c1.amount_minor = 800, format('2h at $4.00 must cost 800, got %s', v_c1.amount_minor);
  assert v_c1.currency = 'USD';

  -- ------------------------------------- 2. idempotency: same key, same row
  v_again := public.start_contribution(v_gpu, 2000, 'key-aaaa-0001');
  assert v_again.id = v_c1.id, 'a repeated idempotency key must return the original row';
  v_again := public.start_contribution(v_gpu, 5000, 'key-aaaa-0001');
  assert v_again.id = v_c1.id, 'even with a different quantity the key wins: no second charge';
  assert v_again.amount_minor = 800, 'and the original price is preserved';

  select count(*) into v_count from public.contributions where item_id = v_gpu;
  assert v_count = 1, format('expected exactly 1 contribution row, found %s', v_count);

  -- ------------------------------- 3. only the service role can move money
  begin
    perform public.apply_payment_event('stripe', 'evt_1', v_c1.id, 'pi_1', 800);
    raise exception 'expected a service-role rejection';
  exception when sqlstate '42501' then
    v_err := sqlerrm;
  end;
  assert v_err like '%service role%', format('unexpected error: %s', v_err);

  -- ------------------------------------------------------ 4. capture
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_res from public.apply_payment_event('stripe', 'evt_1', v_c1.id, 'pi_1', 800);
  assert v_res.applied, 'first capture must apply';
  assert v_res.contribution_status = 'paid';
  assert not v_res.item_now_funded, 'item is not full yet';

  -- ---------------------------------- 5. replay the identical provider event
  select * into v_res from public.apply_payment_event('stripe', 'evt_1', v_c1.id, 'pi_1', 800);
  assert not v_res.applied, 'a replayed event must not apply twice';
  assert v_res.reason = 'duplicate_event', format('got reason %s', v_res.reason);

  -- --------------------------- 6. a NEW event for an already-paid contribution
  select * into v_res from public.apply_payment_event('stripe', 'evt_2', v_c1.id, 'pi_1', 800);
  assert not v_res.applied;
  assert v_res.reason = 'already_paid', format('got reason %s', v_res.reason);

  -- ------------------------------------------------ 7. progress is derived
  assert chipin.qty_funded(v_gpu) = 2000;
  assert chipin.amount_funded(v_gpu) = 800;
  assert (select progress_bp from public.v_item_progress where item_id = v_gpu) = 3333;

  -- ------------------------------------------------- 8. overfunding is refused
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  begin
    perform public.start_contribution(v_gpu, 5000, 'key-bbbb-0002');
    raise exception 'expected an overfunding rejection';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%remaining%', format('unexpected error: %s', v_err);

  -- ------------------------------------- 9. a mismatched capture is refused
  v_c2 := public.start_contribution(v_gpu, 1000, 'key-cccc-0003');
  assert v_c2.amount_minor = 400;

  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_res from public.apply_payment_event('stripe', 'evt_3', v_c2.id, 'pi_3', 401);
  assert not v_res.applied, 'a capture of the wrong amount must never apply';
  assert v_res.reason = 'amount_mismatch';
  assert v_res.contribution_status = 'failed';
  assert chipin.qty_funded(v_gpu) = 2000, 'progress must not move on a mismatch';

  -- a failed contribution cannot later be paid by a clean event
  select * into v_res from public.apply_payment_event('stripe', 'evt_4', v_c2.id, 'pi_3', 400);
  assert not v_res.applied;
  assert v_res.reason = 'contribution_failed';

  -- --------------------------------------------- 10. completing the item
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  v_c3 := public.start_contribution(v_gpu, 4000, 'key-dddd-0004');
  assert v_c3.amount_minor = 1600, format('4h at $4.00 must cost 1600, got %s', v_c3.amount_minor);

  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_res from public.apply_payment_event('stripe', 'evt_5', v_c3.id, 'pi_5', 1600);
  assert v_res.applied;
  assert v_res.item_now_funded, 'the final capture must flip the item to funded';

  assert (select status from public.resource_items where id = v_gpu) = 'funded';
  assert (select progress_bp from public.v_item_progress where item_id = v_gpu) = 10000;

  -- ------------------------------------- 11. a funded item stops accepting
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  begin
    perform public.start_contribution(v_gpu, 1, 'key-eeee-0005');
    raise exception 'expected a closed-item rejection';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%not accepting%', format('unexpected error: %s', v_err);

  -- -------------------------------------------- 12. quote expiry housekeeping
  perform public.start_contribution(v_month, 1000, 'key-ffff-0006');
  update public.contributions
     set quote_expires_at = now() - interval '1 minute'
   where item_id = v_month and status = 'pending';

  perform set_config('request.jwt.claim.role', 'service_role', true);
  assert public.claim_expired_quotes() = 1, 'the stale quote must be claimed';
  assert (select status from public.contributions where idempotency_key = 'key-ffff-0006') = 'expired';
  assert public.claim_expired_quotes() = 0, 'and claiming is idempotent';

  -- ------------------------------------ 13. guest backers need an email, not a login
  -- guests now arrive through the contribution gateway, which is the only
  -- caller able to present a verified actor of null
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claim.role', 'service_role', true);
  v_c1 := public.start_contribution_for(null, v_month, 500, 'key-gggg-0007', 'from a lurker', false, 'Lurker@Example.com');
  assert v_c1.contributor_id is null;
  assert v_c1.contributor_email = 'lurker@example.com', 'guest email is normalised';
  assert v_c1.contributor_scope = 'lurker@example.com', 'and scopes the idempotency key';
  assert v_c1.amount_minor = 1250, '0.5 month at $25.00';

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);

  raise notice 'funding lifecycle: all assertions passed';
end $$;
