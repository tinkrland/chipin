-- ============================================================================
-- 2800 :: a refund is a debt until it is settled
--
-- the assertions here are about one sentence: recording a refund is not paying
-- one. before 0033 a refund posted straight to platform:clearing, so the ledger
-- said the money was settled the instant the intent was recorded, and a bucket
-- full of closed refunds looked like money the platform had.
-- ============================================================================
do $$
declare
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');
  v_proj     uuid := tests.id('project');
  v_item     uuid;
  v_c        public.contributions;
  v_pay      record;
  v_settled  public.contributions;
  v_pending  bigint;
  v_pending_before bigint;
  v_clearing_before bigint;
  v_clearing_after  bigint;
  v_n        integer;
  v_events   integer;
  v_row      record;
begin
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 901, 'ten hours of h100', 'hour', 1, 260, 10, 'compute', 'h100')
  returning id into v_item;

  perform public.set_item_payees(v_item, array['gmicloud']);

  v_c := public.start_contribution(v_item, 4, 'key-refund-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_refund_1', v_c.id, 'pi_refund_1', v_c.total_charge_minor);

  select * into v_c from public.contributions where id = v_c.id;

  if chipin.item_escrow_minor(v_item) <> 1040 then
    raise exception 'expected 1040 in escrow before the refund, got %',
      chipin.item_escrow_minor(v_item);
  end if;

  select coalesce(balance_minor, 0) into v_clearing_before
  from chipin.v_account_balances where account_code = 'platform:clearing';
  v_clearing_before := coalesce(v_clearing_before, 0);

  -- other suites have already refunded things, so every assertion here is a
  -- delta rather than an absolute
  select coalesce(balance_minor, 0) into v_pending_before
  from chipin.v_account_balances where account_code = 'platform:refunds_pending';
  v_pending_before := coalesce(v_pending_before, 0);

  -- ------------------------------------------------------- the refund ---
  v_c := public.refund_contribution(v_c.id, 'backer changed their mind');

  if chipin.item_escrow_minor(v_item) <> 0 then
    raise exception 'the refund must leave the item escrow, got %',
      chipin.item_escrow_minor(v_item);
  end if;

  -- the money is owed, not settled
  select coalesce(balance_minor, 0) into v_pending
  from chipin.v_account_balances where account_code = 'platform:refunds_pending';
  if coalesce(v_pending, 0) <> v_pending_before + v_c.total_charge_minor then
    raise exception 'expected % more owed in platform:refunds_pending, got % on top of %',
      v_c.total_charge_minor, coalesce(v_pending, 0), v_pending_before;
  end if;

  select coalesce(balance_minor, 0) into v_clearing_after
  from chipin.v_account_balances where account_code = 'platform:clearing';
  if coalesce(v_clearing_after, 0) <> v_clearing_before then
    raise exception 'recording a refund must not settle it: clearing moved from % to %',
      v_clearing_before, v_clearing_after;
  end if;

  if v_c.refund_settled_at is not null then
    raise exception 'a fresh refund must start unsettled';
  end if;

  select count(*) into v_n from public.v_refunds_pending where contribution_id = v_c.id;
  if v_n <> 1 then
    raise exception 'the refund must show up in the queue, found %', v_n;
  end if;

  -- -------------------------------------------- who is allowed to settle ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  begin
    perform public.settle_refund(v_c.id, 're_should_not_work');
    raise exception 'expected an authenticated caller to be refused';
  exception when insufficient_privilege then
    null;
  end;

  perform set_config('request.jwt.claim.role', 'service_role', true);

  begin
    perform public.settle_refund(v_c.id, '   ');
    raise exception 'expected a blank reference to be refused';
  exception when sqlstate '22023' then
    null;
  end;

  -- ------------------------------------------------------- settling it ---
  select count(*) into v_events from chipin.domain_events where type = 'contribution.refund_settled';

  v_settled := public.settle_refund(v_c.id, 're_3Qrefund');

  if v_settled.refund_settled_at is null then
    raise exception 'settling must record when';
  end if;
  if v_settled.refund_ref <> 're_3Qrefund' then
    raise exception 'settling must record the provider reference, got %', v_settled.refund_ref;
  end if;

  select coalesce(balance_minor, 0) into v_pending
  from chipin.v_account_balances where account_code = 'platform:refunds_pending';
  if coalesce(v_pending, 0) <> v_pending_before then
    raise exception 'the debt must be gone once settled: expected back to %, got %',
      v_pending_before, v_pending;
  end if;

  select coalesce(balance_minor, 0) into v_clearing_after
  from chipin.v_account_balances where account_code = 'platform:clearing';
  if v_clearing_after <> v_clearing_before + v_c.total_charge_minor then
    raise exception 'settling must post the money to clearing: expected %, got %',
      v_clearing_before + v_c.total_charge_minor, v_clearing_after;
  end if;

  select count(*) into v_n from chipin.domain_events where type = 'contribution.refund_settled';
  if v_n <> v_events + 1 then
    raise exception 'expected one refund_settled event, got % new', v_n - v_events;
  end if;

  select count(*) into v_n from public.v_refunds_pending where contribution_id = v_c.id;
  if v_n <> 0 then
    raise exception 'a settled refund must leave the queue, % still listed', v_n;
  end if;

  -- -------------------------------------------------------- a retry is a retry ---
  v_settled := public.settle_refund(v_c.id, 're_3Qrefund');

  select coalesce(balance_minor, 0) into v_pending
  from chipin.v_account_balances where account_code = 'platform:clearing';
  if v_pending <> v_clearing_before + v_c.total_charge_minor then
    raise exception 'a second settle must not move money again, clearing is %', v_pending;
  end if;

  select count(*) into v_n from chipin.ledger_transactions
  where kind = 'refund_settled' and contribution_id = v_c.id;
  if v_n <> 1 then
    raise exception 'expected exactly one refund_settled transaction, found %', v_n;
  end if;

  -- ------------------------------------------- only a refunded row settles ---
  v_c := public.start_contribution(v_item, 1, 'key-refund-2');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_refund_2', v_c.id, 'pi_refund_2', v_c.total_charge_minor);

  begin
    perform public.settle_refund(v_c.id, 're_too_early');
    raise exception 'expected settling a paid contribution to be refused';
  exception when sqlstate '22023' then
    null;
  end;

  -- ------------------------------------------------ the record is coherent ---
  select * into v_row from public.contributions where id = v_c.id;
  begin
    update public.contributions set refund_settled_at = now() where id = v_c.id;
    raise exception 'expected a settlement time without a reference to be refused';
  exception when sqlstate '23514' then
    null;
  end;

  -- ---------------------------------------------------- the ledger holds ---
  select coalesce(sum(balance_minor), 0) into v_pending from chipin.v_account_balances;
  if v_pending <> 0 then
    raise exception 'the ledger must balance after a refund and a settlement, got %', v_pending;
  end if;

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  raise notice '2800 refund settlement: all assertions passed';
end $$;

\echo 'refund settlement: all assertions passed'
