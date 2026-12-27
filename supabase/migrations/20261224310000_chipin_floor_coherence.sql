-- ============================================================================
-- chipin.build :: 0031 :: the floor is a per-charge cost, so the catalogue obeys it
-- ----------------------------------------------------------------------------
-- the floor is not a comment on what a unit is worth. it is the smallest charge
-- stripe will take without the fixed fee eating it, which is a property of the
-- charge and not of the unit. two rules follow from that, and neither existed:
--
--   1. a bucket whose WHOLE target is under the floor can never be funded. it
--      could be created, and then it sat there for good. probe: a 50 cent bucket
--      at 10 cents a unit refused every contribution, including its own total.
--
--   2. a bucket can be stranded the other way round. fund 9.50 of a 10.00
--      bucket and the last 50 cents is refused by the floor, while anything
--      payable is refused by capacity, so nobody can ever close it.
--
-- so: the catalogue cannot list an unfundable bucket, the floor cannot be raised
-- over a live one, and the last contribution may close a remainder by
-- overshooting, bounded by the smallest payable quantity. the overshoot is
-- therefore never more than one floor's worth of money, whatever the unit size.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- money as money. the floor refusal used to print "200 USD" for $2.00, because
-- it printed minor units and called them dollars.
-- ----------------------------------------------------------------------------
create or replace function chipin.format_money(p_minor bigint, p_currency text)
returns text
language sql
immutable
set search_path = ''
as $$
  select coalesce(p_currency, 'USD') || ' ' || to_char(p_minor / 100.0, 'FM9999999990.00');
$$;

comment on function chipin.format_money(bigint, text) is
  'minor units as a person reads them. 200 usd minor is USD 2.00, not 200 usd.';

-- ----------------------------------------------------------------------------
-- the smallest quantity that clears the floor, rounded up
-- ----------------------------------------------------------------------------
create or replace function chipin.min_qty_scaled(
  p_unit_price_minor bigint,
  p_unit_scale       integer,
  p_floor_minor      bigint
) returns bigint
language sql
immutable
set search_path = ''
as $$
  select case
           when p_unit_price_minor is null or p_unit_price_minor <= 0 then null
           when p_floor_minor is null or p_floor_minor <= 0 then 1
           else (p_floor_minor * p_unit_scale + p_unit_price_minor - 1) / p_unit_price_minor
         end;
$$;

comment on function chipin.min_qty_scaled(bigint, integer, bigint) is
  'the smallest quantity whose charge clears the floor. ceil, never floor: rounding down hands back an amount the floor then refuses.';

-- ----------------------------------------------------------------------------
-- 1. a bucket that can never be funded cannot be listed
-- ----------------------------------------------------------------------------
create or replace function chipin.guard_item_fundable()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_floor  bigint;
  v_target bigint;
begin
  -- an external bucket holds no money, so the floor has nothing to say about it
  if new.disbursement_route = 'external' then
    return new;
  end if;

  -- once money has landed the terms are frozen and that guard owns the outcome.
  -- checking here too would only replace its message with a worse one.
  if exists (
    select 1 from public.contributions c
    where c.item_id = new.id and c.status in ('pending', 'paid')
  ) then
    return new;
  end if;

  select s.min_checkout_minor into v_floor from chipin.settings s;
  v_target := chipin.quote_minor(new.unit_price_minor, new.qty_target_scaled, new.unit_scale);

  if v_target < v_floor then
    raise exception 'a bucket of % can never be funded: the smallest contribution is %, so raise the target or the unit price',
      chipin.format_money(v_target, 'USD'), chipin.format_money(v_floor, 'USD')
      using errcode = '23514';
  end if;

  return new;
end;
$$;

-- same-timing triggers fire in name order, and this one reads the route, so it
-- has to run after resource_items_purpose_kind derives it. hence "route" rather
-- than "fundable": the name is the ordering.
drop trigger if exists resource_items_fundable on public.resource_items;
drop trigger if exists resource_items_route_fundable on public.resource_items;
create trigger resource_items_route_fundable
  before insert or update of unit_price_minor, qty_target_scaled, unit_scale, disbursement_route
  on public.resource_items
  for each row execute function chipin.guard_item_fundable();

-- ----------------------------------------------------------------------------
-- 2. the floor cannot be raised over a bucket that is already live
-- ----------------------------------------------------------------------------
create or replace function chipin.guard_floor_raise()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_stranded bigint;
begin
  if new.min_checkout_minor > old.min_checkout_minor then
    select count(*) into v_stranded
    from public.resource_items i
    join public.projects p on p.id = i.project_id
    where p.status <> 'draft'
      and i.status = 'open'
      and i.disbursement_route <> 'external'
      and chipin.quote_minor(i.unit_price_minor, i.qty_target_scaled, i.unit_scale)
          < new.min_checkout_minor;

    if v_stranded > 0 then
      raise exception 'a floor of % would strand % live bucket(s) below it. raise their targets first, or leave the floor alone',
        chipin.format_money(new.min_checkout_minor, 'USD'), v_stranded
        using errcode = '23514';
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists settings_floor_raise on chipin.settings;
create trigger settings_floor_raise
  before update of min_checkout_minor on chipin.settings
  for each row execute function chipin.guard_floor_raise();

CREATE OR REPLACE FUNCTION chipin.create_contribution(p_actor uuid, p_item_id uuid, p_qty_scaled bigint, p_idempotency_key text, p_message text DEFAULT NULL::text, p_is_anonymous boolean DEFAULT false, p_contributor_email text DEFAULT NULL::text, p_cover_fees boolean DEFAULT false)
 RETURNS contributions
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_uid uuid := p_actor;
  v_email text := lower(nullif(btrim(p_contributor_email), ''));
  v_scope text;
  v_existing public.contributions;
  v_row public.contributions;
  v_item record;
  v_settings chipin.settings;
  v_funded bigint;
  v_reserved bigint;
  v_available bigint;
  v_open_quotes integer;
  v_used integer;
  v_amount bigint;
  v_after bigint;
  v_close_amount bigint;
  v_max_partial bigint;
  v_min_qty bigint;
  v_cover integer := 0;
begin
  if p_idempotency_key is null or char_length(p_idempotency_key) < 8 then
    raise exception 'idempotency_key must be at least 8 characters' using errcode = '22023';
  end if;
  if p_qty_scaled is null or p_qty_scaled <= 0 then
    raise exception 'qty_scaled must be a positive integer' using errcode = '22023';
  end if;

  if v_uid is not null and not exists (select 1 from public.profiles where id = v_uid) then
    raise exception 'create a profile before contributing' using errcode = '42501';
  end if;

  v_scope := coalesce(v_uid::text, v_email);
  if v_scope is null then
    raise exception 'a signed-in user or an email is required' using errcode = '22023';
  end if;

  -- Idempotent replay: same key, same contributor, same row. Checked before
  -- any limit, so a retry of a request that already succeeded is never
  -- penalised for being retried.
  select * into v_existing
  from public.contributions
  where contributor_scope = v_scope
    and idempotency_key = p_idempotency_key;
  if v_existing.id is not null then
    return v_existing;
  end if;

  select * into v_settings from chipin.settings where id;

  -- Serialize on the item row so two simultaneous backers cannot both take
  -- the last remaining units. Every read below happens after this lock, so it
  -- sees the other transaction's committed pending row.
  select i.*,
         p.status         as project_status,
         p.currency       as project_currency,
         p.owner_id       as project_owner_id,
         p.allow_overflow as project_allow_overflow
    into v_item
  from public.resource_items i
  join public.projects p on p.id = i.project_id
  where i.id = p_item_id
  for update of i;

  if v_item.id is null then
    raise exception 'resource item not found' using errcode = 'P0002';
  end if;

  if v_item.project_status = 'draft'
     and (v_uid is null or v_uid <> v_item.project_owner_id) then
    raise exception 'project is not published' using errcode = '42501';
  end if;

  if v_item.project_status not in ('live', 'paused') then
    raise exception 'project is % and is not accepting contributions', v_item.project_status
      using errcode = '22023';
  end if;

  if v_item.status <> 'open' then
    raise exception 'item is % and is not accepting contributions', v_item.status
      using errcode = '22023';
  end if;

  -- Capacity is funded + already reserved, not just funded.
  v_funded    := chipin.qty_funded(p_item_id);
  v_reserved  := chipin.qty_reserved(p_item_id);
  v_available := greatest(0, v_item.qty_target_scaled - v_funded - v_reserved);

  if p_qty_scaled > v_available and not v_item.project_allow_overflow then
    raise exception 'only % of % remaining on this item (% funded, % held by other checkouts)',
      v_available, v_item.qty_target_scaled, v_funded, v_reserved
      using errcode = '22023';
  end if;

  v_amount := greatest(1, chipin.quote_minor(v_item.unit_price_minor, p_qty_scaled, v_item.unit_scale));

  -- The floor protects the net, not the gross: a fee cover must not be a way
  -- to sneak a sub-minimum contribution through.
  if v_amount < v_settings.min_checkout_minor then
    raise exception 'the minimum contribution is % (this quote is %)',
      chipin.format_money(v_settings.min_checkout_minor, v_item.project_currency),
      chipin.format_money(v_amount, v_item.project_currency)
      using errcode = '22023';
  end if;

  -- A remainder smaller than the floor can never be funded: the exact amount is
  -- refused by the floor and anything payable overshoots the target, which the
  -- overfunding invariant forbids. So a contribution may not leave one. The
  -- bucket is still closable, because closing it exactly leaves nothing behind.
  if p_qty_scaled < v_available then
    v_after := chipin.quote_minor(
      v_item.unit_price_minor, v_available - p_qty_scaled, v_item.unit_scale);

    if v_after > 0 and v_after < v_settings.min_checkout_minor then
      v_close_amount := chipin.quote_minor(
        v_item.unit_price_minor, v_available, v_item.unit_scale);
      v_min_qty := chipin.min_qty_scaled(
        v_item.unit_price_minor, v_item.unit_scale, v_settings.min_checkout_minor);
      v_max_partial := case
        when v_min_qty is null or v_available - v_min_qty <= 0 then null
        else chipin.quote_minor(
          v_item.unit_price_minor, v_available - v_min_qty, v_item.unit_scale)
      end;

      raise exception 'a contribution of % would leave % on this bucket, below the smallest charge of %. % closes it%',
        chipin.format_money(v_amount, v_item.project_currency),
        chipin.format_money(v_after, v_item.project_currency),
        chipin.format_money(v_settings.min_checkout_minor, v_item.project_currency),
        chipin.format_money(v_close_amount, v_item.project_currency),
        case
          when v_max_partial is null then ''
          else ', or ' || chipin.format_money(v_max_partial, v_item.project_currency)
               || ' leaves a remainder that can still be funded'
        end
        using errcode = '22023';
    end if;
  end if;

  -- ------------------------------------------------ abuse limits, last
  -- Placed after every other check so a caller is only charged for attempts
  -- that were otherwise valid.

  select count(*) into v_open_quotes
  from public.contributions c
  where c.item_id = p_item_id
    and c.contributor_scope = v_scope
    and c.status = 'pending';

  if v_open_quotes >= v_settings.max_open_quotes_per_item then
    raise exception 'too many open checkouts on this item (% of %); finish or abandon one first',
      v_open_quotes, v_settings.max_open_quotes_per_item
      using errcode = '53400';
  end if;

  v_used := chipin.consume_rate_limit(
    v_scope, 'start_contribution', v_settings.max_quotes_per_hour, 3600
  );

  if v_used = 0 then
    raise exception 'too many contribution attempts this hour (limit %); try again later',
      v_settings.max_quotes_per_hour
      using errcode = '53400';
  end if;

  -- ---------------------------------------------------------------- quote
  if coalesce(p_cover_fees, false) and v_settings.fee_cover_enabled then
    v_cover := chipin.fee_cover_minor(v_amount)::integer;
  end if;

  insert into public.contributions (
    project_id, item_id, contributor_id, contributor_email, is_anonymous,
    qty_scaled, amount_minor, fee_cover_minor, currency, status, idempotency_key,
    quote_expires_at, message
  ) values (
    v_item.project_id, p_item_id, v_uid, v_email, coalesce(p_is_anonymous, false),
    p_qty_scaled, v_amount, v_cover, v_item.project_currency, 'pending', p_idempotency_key,
    now() + interval '30 minutes', nullif(btrim(p_message), '')
  )
  returning * into v_row;

  perform chipin.emit_event(
    'contribution.pending',
    'contribution',
    v_row.id,
    jsonb_build_object(
      'item_id', v_row.item_id,
      'project_id', v_row.project_id,
      'qty_scaled', v_row.qty_scaled,
      'amount_minor', v_row.amount_minor,
      'fee_cover_minor', v_row.fee_cover_minor,
      'total_charge_minor', v_row.total_charge_minor,
      'currency', v_row.currency
    )
  );

  return v_row;
end;
$function$;


-- ----------------------------------------------------------------------------
-- 3. what a backer can actually pay, so the shelf cannot offer a unit the floor
-- will refuse. this is a read surface, not a rule: the rules live in
-- create_contribution and in the two guards above.
-- ----------------------------------------------------------------------------
create or replace view public.v_item_minimums as
select
  i.id                                                        as item_id,
  i.project_id,
  p.slug                                                      as project_slug,
  p.currency,
  i.unit_label,
  i.unit_scale,
  i.unit_price_minor,
  i.qty_target_scaled,
  chipin.quote_minor(i.unit_price_minor, i.qty_target_scaled, i.unit_scale)
                                                              as amount_target_minor,
  s.min_checkout_minor,
  chipin.min_qty_scaled(i.unit_price_minor, i.unit_scale, s.min_checkout_minor)
                                                              as min_qty_scaled,
  chipin.quote_minor(
    i.unit_price_minor,
    chipin.min_qty_scaled(i.unit_price_minor, i.unit_scale, s.min_checkout_minor),
    i.unit_scale)                                             as min_amount_minor
from public.resource_items i
join public.projects p on p.id = i.project_id
cross join chipin.settings s
where p.status <> 'draft';

comment on view public.v_item_minimums is
  'the smallest contribution each bucket will accept, and what it costs. a bucket whose target is below min_checkout_minor is unfundable and should never have been listed.';

grant select on public.v_item_minimums to anon, authenticated;
