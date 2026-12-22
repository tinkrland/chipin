-- ============================================================================
-- chipin.build :: 0002 :: deterministic money + unit arithmetic
-- ----------------------------------------------------------------------------
-- THE ONE RULE OF THIS SCHEMA:
--   No floating point anywhere. Ever. Not in a column, not in a function,
--   not in a cast. Money is integer minor units (cents). Quantity is an
--   integer number of scaled units (milli-units by default).
--
-- Consequences, by design:
--   * $4.00/hour is stored as unit_price_minor = 400, unit_scale = 1000.
--     Six hours is qty_scaled = 6000. Cost = 2400 cents. Exact.
--   * Half an hour is qty_scaled = 500 -> 200 cents. Exact.
--   * A third of an hour is qty_scaled = 333 -> 133 cents (1.332 rounded
--     half-up). Deterministic: the same row always yields the same answer.
--   * Every amount the client sees was computed by the server from stored
--     integers. The client never multiplies money.
--
-- Rounding is half-up on magnitudes (banker's rounding is NOT used: two
-- different people funding the same fraction must get the same price).
-- ============================================================================

create schema if not exists chipin;
comment on schema chipin is
  'Internal chipin machinery: ledger, provider events, math helpers. Not exposed through the API.';

-- Integer division, rounding half up, for non-negative operands.
create or replace function chipin.div_round_half_up(p_numerator bigint, p_denominator bigint)
returns bigint
language sql
immutable
strict
set search_path = ''
as $$
  select (p_numerator + p_denominator / 2) / p_denominator;
$$;

comment on function chipin.div_round_half_up(bigint, bigint) is
  'Floor((a + b/2) / b) for non-negative a and positive b. Pure, immutable, no floats.';

-- Price of p_qty_scaled units, in minor currency units.
--   p_unit_price_minor : price of ONE whole unit
--   p_qty_scaled       : quantity * unit_scale
--   p_unit_scale       : units per whole unit (power of ten)
create or replace function chipin.quote_minor(
  p_unit_price_minor bigint,
  p_qty_scaled bigint,
  p_unit_scale integer
)
returns bigint
language sql
immutable
strict
set search_path = ''
as $$
  select case
    when p_unit_price_minor <= 0
      or p_qty_scaled <= 0
      or p_unit_scale <= 0 then null
    else chipin.div_round_half_up(p_unit_price_minor * p_qty_scaled, p_unit_scale::bigint)
  end;
$$;

comment on function chipin.quote_minor(bigint, bigint, integer) is
  'Exact price of a scaled quantity. Same inputs always produce the same minor-unit amount.';

-- Inverse direction: how many whole scaled units does p_amount_minor buy?
-- Floors, so we never hand out more compute than was paid for.
create or replace function chipin.units_for_minor(
  p_unit_price_minor bigint,
  p_amount_minor bigint,
  p_unit_scale integer
)
returns bigint
language sql
immutable
strict
set search_path = ''
as $$
  select case
    when p_unit_price_minor <= 0
      or p_amount_minor <= 0
      or p_unit_scale <= 0 then null
    else (p_amount_minor * p_unit_scale) / p_unit_price_minor
  end;
$$;

comment on function chipin.units_for_minor(bigint, bigint, integer) is
  'Amount-first quoting: floors the unit count so a backer never receives more than they paid for.';

-- Progress in basis points (0..10000), integer division, hard-capped at 100%.
create or replace function chipin.progress_bp(p_funded_scaled bigint, p_target_scaled bigint)
returns integer
language sql
immutable
strict
set search_path = ''
as $$
  select case
    when p_target_scaled <= 0 then 0
    when p_funded_scaled <= 0 then 0
    else least(10000, ((p_funded_scaled * 10000) / p_target_scaled))::integer
  end;
$$;

comment on function chipin.progress_bp(bigint, bigint) is
  'Progress bar fill, in basis points. 10000 = fully funded. Truncating, so 100% means actually 100%.';
