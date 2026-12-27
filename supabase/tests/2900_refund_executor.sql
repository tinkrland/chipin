-- ============================================================================
-- 2900 :: the refund executor
--
-- the assertions here are about the one failure that costs real money: two
-- workers paying the same debt. localstripe will refund the same payment intent
-- twice and answer 200 both times, so the provider is not the guard. the lease
-- is, and these are the tests that make it one.
-- ============================================================================
do $$
declare
  v_builder  uuid := tests.id('builder');
  v_proj     uuid := tests.id('project');
  v_item     uuid;
  v_c        public.contributions;
  v_pay      record;
  v_claimed  public.contributions[];
  v_row      record;
  v_err      text;
  v_n        integer;
begin
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 951, 'hours for the refund queue', 'hour', 1, 260, 20, 'compute', 'h100')
  returning id into v_item;

  perform public.set_item_payees(v_item, array['gmicloud']);

  v_c := public.start_contribution(v_item, 4, 'key-exec-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_exec_1', v_c.id, 'pi_exec_1', v_c.total_charge_minor);

  select * into v_c from public.contributions where id = v_c.id;

  -- a paid contribution is not a refund, so it is not in the queue
  select count(*) into v_n from public.v_refunds_pending where contribution_id = v_c.id;
  if v_n <> 0 then
    raise exception 'a paid contribution must not be in the refund queue';
  end if;

  v_c := public.refund_contribution(v_c.id, 'backer asked');

  -- ------------------------------------------------------- what is payable ---
  select * into v_row from public.v_refunds_pending where contribution_id = v_c.id;
  if v_row.state <> 'ready' then
    raise exception 'expected the debt to be ready, got %', v_row.state;
  end if;
  if not v_row.payable then
    raise exception 'a debt with a payment reference and attempts left must be payable';
  end if;

  -- ------------------------------------------------------------ claiming ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  begin
    perform public.claim_refunds('worker-a', 10, 120, 3);
    raise exception 'expected an authenticated caller to be refused a claim';
  exception when insufficient_privilege then
    null;
  end;

  perform set_config('request.jwt.claim.role', 'service_role', true);

  begin
    perform public.claim_refunds('  ', 10, 120, 3);
    raise exception 'expected a blank worker name to be refused';
  exception when sqlstate '22023' then
    null;
  end;

  begin
    perform public.claim_refunds('worker-a', 10, 5, 3);
    raise exception 'expected a five second lease to be refused';
  exception when sqlstate '22023' then
    null;
  end;

  select array_agg(c) into v_claimed from public.claim_refunds('worker-a', 10, 120, 3) c;
  if array_length(v_claimed, 1) < 1 then
    raise exception 'expected the debt to be claimed';
  end if;

  -- the second worker gets nothing: this is the double refund guard
  select count(*) into v_n from public.claim_refunds('worker-b', 10, 120, 3);
  if v_n <> 0 then
    raise exception 'a leased debt must not be claimable by another worker, % taken', v_n;
  end if;

  select * into v_row from public.v_refunds_pending where contribution_id = v_c.id;
  if v_row.state <> 'leased' or v_row.refund_claimed_by <> 'worker-a' then
    raise exception 'expected the queue to say leased by worker-a, got % by %',
      v_row.state, v_row.refund_claimed_by;
  end if;
  if v_row.refund_attempts <> 1 then
    raise exception 'expected one attempt, got %', v_row.refund_attempts;
  end if;

  -- ------------------------------------------------ releasing hands it back ---
  perform public.release_refund(v_c.id, 'card_declined');

  select * into v_row from public.v_refunds_pending where contribution_id = v_c.id;
  if v_row.state <> 'ready' then
    raise exception 'a released debt must be ready again, got %', v_row.state;
  end if;
  if v_row.refund_last_error <> 'card_declined' then
    raise exception 'the release must keep the reason, got %', v_row.refund_last_error;
  end if;
  if v_row.refund_leased_until is not null or v_row.refund_claimed_by is not null then
    raise exception 'a released debt must not still be leased';
  end if;

  -- and it can be claimed again
  select count(*) into v_n from public.claim_refunds('worker-c', 10, 120, 3) c
  where c.id = v_c.id;
  if v_n <> 1 then
    raise exception 'a released debt must be claimable again, % claims', v_n;
  end if;

  -- ------------------------------------------------------- settling it ---
  perform public.settle_refund(v_c.id, 're_exec_1');

  select * into v_row from public.v_refunds_pending where contribution_id = v_c.id;
  if v_row is not null then
    raise exception 'a settled refund must leave the queue';
  end if;

  select * into v_row from public.contributions where id = v_c.id;
  if v_row.refund_leased_until is not null then
    raise exception 'settling must clear the lease';
  end if;
  if v_row.refund_claimed_by is not null or v_row.refund_last_error is not null then
    raise exception 'settling must clear the claim and the last error';
  end if;

  -- a settled refund is never claimed again
  select count(*) into v_n from public.claim_refunds('worker-d', 10, 120, 3) c
  where c.id = v_c.id;
  if v_n <> 0 then
    raise exception 'a settled refund must never be claimed again, % claims', v_n;
  end if;

  begin
    perform public.release_refund(v_c.id, 'too late');
    raise exception 'expected releasing a settled refund to be refused';
  exception when sqlstate '22023' then
    null;
  end;

  -- ------------------------------------------- a debt with no reference ---
  -- the executor cannot pay it, and it must not burn attempts pretending to
  v_c := public.start_contribution(v_item, 2, 'key-exec-2');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_exec_2', v_c.id, null, v_c.total_charge_minor);

  select * into v_c from public.contributions where id = v_c.id;
  v_c := public.refund_contribution(v_c.id, 'no payment reference');

  select * into v_row from public.v_refunds_pending where contribution_id = v_c.id;
  if v_row.state <> 'no_payment_reference' then
    raise exception 'expected the queue to say no_payment_reference, got %', v_row.state;
  end if;
  if v_row.payable then
    raise exception 'a debt with no payment reference must not be payable';
  end if;

  select count(*) into v_n from public.claim_refunds('worker-e', 10, 120, 3) c
  where c.id = v_c.id;
  if v_n <> 0 then
    raise exception 'an unpayable debt must not be claimed, % claims', v_n;
  end if;

  -- ------------------------------------------------- attempts run out ---
  update public.contributions set refund_attempts = 3 where id = v_c.id;
  update public.contributions set provider_ref = 'pi_exec_2' where id = v_c.id;

  select * into v_row from public.v_refunds_pending where contribution_id = v_c.id;
  if v_row.state <> 'attempts_exhausted' or v_row.payable then
    raise exception 'expected attempts_exhausted and not payable, got % / %',
      v_row.state, v_row.payable;
  end if;

  select count(*) into v_n from public.claim_refunds('worker-f', 10, 120, 3) c
  where c.id = v_c.id;
  if v_n <> 0 then
    raise exception 'an exhausted debt must not be claimed, % claims', v_n;
  end if;

  -- ---------------------------------------------------- the ledger holds ---
  select coalesce(sum(balance_minor), 0) into v_n from chipin.v_account_balances;
  if v_n <> 0 then
    raise exception 'the ledger must balance, got %', v_n;
  end if;

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  raise notice '2900 refund executor: all assertions passed';
end $$;

\echo 'refund executor: all assertions passed'
