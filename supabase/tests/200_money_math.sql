-- ============================================================================
-- 200 :: money and unit arithmetic is exact and repeatable
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_gpu    uuid := tests.id('item_gpu');    -- $4.00 / GPU hour, target 6 hours
  v_month  uuid := tests.id('item_month');  -- $25.00 / month, target 3 months
  v_q1     record;
  v_q2     record;
  v_q3     record;
  v_err    text;
begin
  -- ---------------------------------------------------------------- pure math
  assert chipin.quote_minor(400, 6000, 1000) = 2400,  '6h at $4.00 must be $24.00';
  assert chipin.quote_minor(400, 500,  1000) = 200,   '0.5h at $4.00 must be $2.00';
  assert chipin.quote_minor(400, 333,  1000) = 133,   '0.333h at $4.00 must round half-up to $1.33';
  assert chipin.quote_minor(400, 1,    1000) = 0,     'pure function does not clamp; the RPC does';
  assert chipin.quote_minor(279, 1000, 1000) = 279,   'one whole unit is exactly the unit price';
  assert chipin.quote_minor(2500, 3000, 1000) = 7500, '3 months at $25.00';

  assert chipin.units_for_minor(400, 1000, 1000) = 2500, '$10.00 at $4.00/h is 2.5h';
  assert chipin.units_for_minor(400, 999,  1000) = 2497, 'floors: $9.99 buys 2.497h, never 2.5h';
  assert chipin.units_for_minor(400, 1,    1000) = 2,    'one cent buys 2 milli-units, not 0';

  assert chipin.progress_bp(2000, 6000) = 3333, 'a third funded';
  assert chipin.progress_bp(6000, 6000) = 10000, 'exactly full';
  assert chipin.progress_bp(9000, 6000) = 10000, 'capped, never 150%';
  assert chipin.progress_bp(0, 6000) = 0, 'nothing yet';

  -- -------------------------------------------------- rounding is idempotent
  select * into v_q1 from public.quote_contribution(v_gpu, 6000);
  select * into v_q2 from public.quote_contribution(v_gpu, 6000);
  assert v_q1.amount_minor = 2400, format('quote for 6h was %s', v_q1.amount_minor);
  assert v_q1.amount_minor = v_q2.amount_minor, 'same quantity must always quote the same price';
  assert v_q1.currency = 'USD';
  assert v_q1.unit_label = 'GPU hour';
  assert v_q1.qty_remaining_scaled = 6000;

  -- ------------------------------------- no fraction of a unit is ever free
  select * into v_q3 from public.quote_contribution(v_gpu, 1);
  assert v_q3.amount_minor = 1, 'a 1-milli-unit slice must clamp to one minor unit, not zero';

  -- ------------------------------------------- amount-first quoting ($10 worth)
  select * into v_q1 from public.quote_contribution_for_amount(v_gpu, 1000);
  assert v_q1.qty_scaled = 2500, format('$10 should buy 2.5h, got %s', v_q1.qty_scaled);
  assert v_q1.amount_minor = 1000, 'the quoted amount must equal what was asked for';

  -- ---------------------------------------------------- capped at what remains
  select * into v_q1 from public.quote_contribution_for_amount(v_month, 1000000);
  assert v_q1.qty_scaled = 3000, 'an oversized amount must clamp to the remaining quantity';
  assert v_q1.amount_minor = 7500, 'and re-price for the clamped quantity, not the requested one';

  -- ------------------------------------- below the smallest step is rejected
  begin
    perform public.quote_contribution_for_amount(v_month, 1);
    raise exception 'expected a below-minimum rejection';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%smallest fundable step%', format('unexpected error: %s', v_err);

  raise notice 'money math: all assertions passed';
end $$;
