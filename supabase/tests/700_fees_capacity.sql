-- ============================================================================
-- 700 :: minimum checkout, fee cover, capacity reservations
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_gpu     uuid := tests.id('item_gpu');
  v_month   uuid := tests.id('item_month');
  v_builder uuid := tests.id('builder');
  v_c       public.contributions;
  v_res     record;
  v_err     text;
  v_fee     bigint;
  v_gross   bigint;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  -- ==================================================== 1. gross-up is exact
  -- $10.00 net, 2.9% + 30c: gross must be 1061, so 1000 survives the fee.
  assert chipin.gross_up_minor(1000) = 1061,
    format('gross_up(1000) should be 1061, got %s', chipin.gross_up_minor(1000));
  assert chipin.fee_cover_minor(1000) = 61,
    format('fee_cover(1000) should be 61, got %s', chipin.fee_cover_minor(1000));

  -- the invariant that matters: the net after the processor's cut is >= what
  -- the project was promised, never less.
  select chipin.gross_up_minor(1000) into v_gross;
  assert v_gross - (v_gross * 290 / 10000) - 30 >= 1000,
    'a grossed-up charge must net at least the requested amount';

  -- rounding goes up, so the platform eats the cent and not the backer
  assert chipin.gross_up_minor(1) = 32, format('gross_up(1) = %s', chipin.gross_up_minor(1));
  assert chipin.fee_cover_minor(400) = 43, format('fee_cover(400) = %s', chipin.fee_cover_minor(400));
  assert chipin.gross_up_minor(0) is null, 'a zero net has no meaningful gross';
  assert chipin.fee_cover_minor(null) = 0, 'a null net must not raise';

  -- ================================================= 2. the floor is enforced
  assert (select min_checkout_minor from public.checkout_terms()) = 200,
    'the configured floor should be 200 minor units';

  perform set_config('request.jwt.claim.role', 'authenticated', true);

  -- 79 hundredths of a $25 month is 198 cents: below the floor
  begin
    perform public.start_contribution(v_month, 79, 'key-mmmm-0023');
    raise exception 'expected a minimum-checkout rejection';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%minimum contribution%', format('unexpected error: %s', v_err);

  -- 80 hundredths is exactly 200: allowed
  v_c := public.start_contribution(v_month, 80, 'key-nnnn-0024');
  assert v_c.amount_minor = 200, format('80 hundredths of $25 is 200, got %s', v_c.amount_minor);
  assert v_c.fee_cover_minor = 0, 'a fee cover is opt-in';

  -- ============================================== 3. the fee cover is opt-in
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.record_payment_failure('stripe', 'evt_floor_cleanup', v_c.id, 'test_cleanup');

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  v_c := public.start_contribution(v_gpu, 1000, 'key-oooo-0025', null, false, null, true);
  assert v_c.amount_minor = 400, 'the funded value is unchanged by a fee cover';
  assert v_c.fee_cover_minor = 43,
    format('1 hour at $4.00 should carry a 43 cent cover, got %s', v_c.fee_cover_minor);
  assert v_c.total_charge_minor = 443,
    format('the charge should be 443, got %s', v_c.total_charge_minor);

  -- the floor protects the net, not the gross: a cover cannot smuggle a
  -- sub-minimum contribution through
  begin
    perform public.start_contribution(v_month, 1, 'key-pppp-0026', null, false, null, true);
    raise exception 'expected a minimum-checkout rejection even with a fee cover';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%minimum contribution%', format('unexpected error: %s', v_err);

  -- ------------------------------------------ capture the covered charge
  perform set_config('request.jwt.claim.role', 'service_role', true);

  -- charging only the net is now a mismatch, because the provider owes the cover
  select * into v_res from public.apply_payment_event('stripe', 'evt_cover_wrong', v_c.id, 'pi_wrong', 400);
  assert not v_res.applied, 'a capture of the net must not apply when a cover was charged';
  assert v_res.reason = 'amount_mismatch';

  -- a failed row cannot be revived, so re-quote the same units
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  v_c := public.start_contribution(v_gpu, 1000, 'key-qqqq-0027', null, false, null, true);
  assert v_c.fee_cover_minor = 43;

  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_res from public.apply_payment_event(
    'stripe', 'evt_cover_ok', v_c.id, 'pi_cover', v_c.total_charge_minor
  );
  assert v_res.applied, 'the exact total must apply';

  -- ------------------------------------- three legs, balanced, fees separated
  assert (
    select count(*) from chipin.ledger_entries e
    join chipin.ledger_transactions t on t.id = e.transaction_id
    where t.contribution_id = v_c.id and t.kind = 'contribution'
  ) = 3, 'a covered contribution posts three legs';

  assert (
    select coalesce(sum(e.amount_minor), 0) from chipin.ledger_entries e
    join chipin.ledger_transactions t on t.id = e.transaction_id
    where t.contribution_id = v_c.id and t.kind = 'contribution'
      and e.account_code = 'platform:fees' and e.direction = 'credit'
  ) = 43, 'the fee cover is chipin revenue';

  assert (
    select coalesce(sum(e.amount_minor), 0) from chipin.ledger_entries e
    join chipin.ledger_transactions t on t.id = e.transaction_id
    where t.contribution_id = v_c.id and t.kind = 'contribution'
      and e.account_code = 'platform:clearing' and e.direction = 'debit'
  ) = 443, 'clearing holds the full charge';

  -- the project is credited the unit value only, never the cover
  -- 800 already funded from the earlier suites, plus this 400 net, and never
  -- the 43 cent cover
  assert (select amount_funded_minor from public.v_item_progress where item_id = v_gpu) = 1200,
    format('progress should count 800 + 400, got %s',
           (select amount_funded_minor from public.v_item_progress where item_id = v_gpu));

  -- the whole ledger still nets to zero, per currency
  assert not exists (
    select 1 from chipin.v_account_balances
    group by currency having sum(balance_minor) <> 0
  ), 'the ledger must net to zero in every currency';

  -- --------------------------------------------- a refund reverses the cover
  perform public.refund_contribution(v_c.id, 'test_refund');

  assert (
    select coalesce(sum(balance_minor), 0) from chipin.v_account_balances
    where account_code = 'platform:fees'
  ) = 0, 'a refund must give the fee cover back';

  assert not exists (
    select 1 from chipin.v_account_balances
    group by currency having sum(balance_minor) <> 0
  ), 'the ledger must still net to zero after the refund';

  -- ============================================ 4. reservations hold capacity
  -- gpu is back to 2000 funded of 6000, so 4000 are free
  assert (select qty_available_scaled from public.v_item_progress where item_id = v_gpu) = 4000;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  v_c := public.start_contribution(v_gpu, 4000, 'key-rrrr-0028');
  assert v_c.amount_minor = 1600;

  assert chipin.qty_reserved(v_gpu) = 4000, 'a pending quote holds its units';
  assert (select qty_reserved_scaled from public.v_item_progress where item_id = v_gpu) = 4000;
  assert (select qty_available_scaled from public.v_item_progress where item_id = v_gpu) = 0,
    'a second backer must see nothing left';
  assert (select qty_remaining_scaled from public.v_item_progress where item_id = v_gpu) = 4000,
    'but the progress bar still reads target minus funded';

  -- the second quote is refused, which is the whole point. It asks for 1000
  -- units (400 minor), comfortably above the floor, so this can only be
  -- rejected for capacity.
  begin
    perform public.start_contribution(v_gpu, 1000, 'key-ssss-0029');
    raise exception 'expected a capacity rejection while units are reserved';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%remaining%', format('unexpected error: %s', v_err);

  -- ------------------------------------- an abandoned quote frees its units
  perform set_config('request.jwt.claim.role', 'service_role', true);
  update public.contributions
     set quote_expires_at = now() - interval '1 minute'
   where id = v_c.id;

  assert chipin.qty_reserved(v_gpu) = 0,
    'a stale quote stops holding units the moment its window closes';
  assert public.claim_expired_quotes() = 1, 'and the sweeper collects it';
  assert (select status from public.contributions where id = v_c.id) = 'expired';

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  v_c := public.start_contribution(v_gpu, 4000, 'key-tttt-0030');
  assert v_c.amount_minor = 1600, 'the freed units are available again';

  -- ----------------------------- a failed quote frees its units immediately
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.record_payment_failure('stripe', 'evt_cap_declined', v_c.id, 'card_declined');
  assert chipin.qty_reserved(v_gpu) = 0, 'a declined contribution releases its hold';

  -- ================================== 5. the quoted economics stay immutable
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  v_c := public.start_contribution(v_gpu, 1000, 'key-uuuu-0031', null, false, null, true);

  perform set_config('request.jwt.claim.role', 'service_role', true);
  begin
    update public.contributions set fee_cover_minor = 0 where id = v_c.id;
    raise exception 'expected the fee cover to be frozen';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%immutable%', format('unexpected error: %s', v_err);

  -- ==================================================== 6. nothing overfunded
  assert not exists (select 1 from chipin.v_overfunded_items),
    'no item should be funded past its target';

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  raise notice 'fees and capacity: all assertions passed';
end $$;
