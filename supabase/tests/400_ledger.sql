-- ============================================================================
-- 400 :: the ledger balances, refunds reverse cleanly, history is immutable
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_gpu     uuid := tests.id('item_gpu');
  v_c1      uuid;
  v_c3      uuid;
  v_res     record;
  v_imbal   bigint;
  v_err     text;
  v_txn     uuid;
begin
  select id into v_c1 from public.contributions where idempotency_key = 'key-aaaa-0001';
  select id into v_c3 from public.contributions where idempotency_key = 'key-dddd-0004';

  -- ------------------------------------------- 1. the books are balanced
  select coalesce(sum(balance_minor), 0) into v_imbal
  from chipin.v_account_balances;
  assert v_imbal = 0, format('ledger does not balance by %s minor units', v_imbal);

  -- since 0024 the money lands on the items, not on the project. the project
  -- account is still read here, and still must be zero: a non-zero balance would
  -- mean something credited a pooled pot that no longer exists.
  -- coalesce because an account with no entries has no row at all, and a
  -- missing row must read as zero rather than as null.
  assert coalesce((select balance_minor from chipin.v_account_balances
           where account_code = 'project:' || tests.id('project')::text || ':available'), 0) = 0,
         'nothing may credit the project pot any more';
  assert (select coalesce(sum(balance_minor), 0) from chipin.v_account_balances
           where account_code like 'item:%:escrow') = 2400,
         'the items should hold $24.00 before any refund';
  assert (select balance_minor from chipin.v_account_balances
           where account_code = 'platform:clearing') = -2400;

  -- --------------------------------------------------- 2. refund reverses it
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.refund_contribution(v_c3, 'run finished early');

  assert (select status from public.contributions where id = v_c3) = 'refunded';
  assert chipin.amount_funded(v_gpu) = 800, 'progress drops with the refund';
  assert chipin.qty_funded(v_gpu) = 2000;
  assert (select status from public.resource_items where id = v_gpu) = 'open',
         'the item must reopen when it falls back under target';
  assert (select progress_bp from public.v_item_progress where item_id = v_gpu) = 3333;

  assert (select coalesce(sum(balance_minor), 0) from chipin.v_account_balances
           where account_code like 'item:%:escrow') = 800,
         'the refund came out of the item that was backed, leaving $8.00';
  select coalesce(sum(balance_minor), 0) into v_imbal from chipin.v_account_balances;
  assert v_imbal = 0, 'still balanced after the refund';

  -- ------------------------------------------ 3. you cannot refund twice
  begin
    perform public.refund_contribution(v_c3, 'oops');
    raise exception 'expected a double-refund rejection';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%only paid contributions%', format('unexpected error: %s', v_err);

  -- ------------------------------------------ 4. ledger rows are append-only
  begin
    update chipin.ledger_entries set amount_minor = 1;
    raise exception 'expected the append-only guard to fire';
  exception when sqlstate '42501' then
    null;
  end;

  begin
    delete from chipin.ledger_entries;
    raise exception 'expected the append-only guard to fire on delete';
  exception when sqlstate '42501' then
    null;
  end;

  -- ------------------------------------- 5. an unbalanced transaction is refused
  begin
    insert into chipin.ledger_transactions (kind, currency)
    values ('fee', 'USD') returning id into v_txn;

    insert into chipin.ledger_entries (transaction_id, account_code, direction, amount_minor, currency)
    values (v_txn, 'platform:fees', 'credit', 500, 'USD');

    execute 'set constraints all immediate';
    raise exception 'expected a balance violation';
  exception when check_violation then
    null;
  end;

  -- ---------------------------------- 6. quoted economics cannot be rewritten
  begin
    update public.contributions set amount_minor = 1 where id = v_c1;
    raise exception 'expected the immutability guard to fire';
  exception when sqlstate '23514' then
    null;
  end;

  begin
    update public.contributions set qty_scaled = 99999 where id = v_c1;
    raise exception 'expected the immutability guard to fire';
  exception when sqlstate '23514' then
    null;
  end;

  -- ------------- 7. a bucket's unit size freezes once money has landed
  -- 0037 made the price and the target amendable and kept the unit size fixed,
  -- because the size is what every existing contribution was measured in.
  begin
    update public.resource_items
       set unit_scale = case when unit_scale = 100 then 10 else 100 end
     where id = v_gpu;
    raise exception 'expected the unit-size guard to fire';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%unit size cannot change%', format('unexpected error: %s', v_err);


  -- ------------------------------------------ 8. illegal status jumps refused
  begin
    update public.contributions set status = 'refunded' where id = v_c1;
    raise exception 'expected the transition guard to fire';
  exception when sqlstate '23514' then
    null;
  end;

  -- --------------------------------- 9. an item cannot be self-declared funded
  begin
    update public.resource_items set status = 'funded' where id = v_gpu;
    raise exception 'expected the funded-verdict guard to fire';
  exception when sqlstate '23514' then
    null;
  end;

  -- -------------------------------- 10. the outbox recorded the whole story
  assert (select count(*) from chipin.domain_events
           where aggregate_id = v_c1 and type = 'contribution.paid') = 1,
         'a payment must be announced exactly once';
  assert (select count(*) from chipin.domain_events
           where aggregate_id = v_c3 and type = 'contribution.refunded') = 1;
  assert (select count(*) from chipin.domain_events
           where aggregate_id = v_gpu and type = 'item.funded') = 1;

  perform set_config('request.jwt.claim.role', '', true);
  raise notice 'ledger and immutability: all assertions passed';
end $$;
