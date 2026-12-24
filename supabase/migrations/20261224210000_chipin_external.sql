-- ============================================================================
-- chipin.build :: 0021 :: the external route (529 is not escrow)
-- ----------------------------------------------------------------------------
-- I had this wrong in 0019 and in docs/registries-and-rail.md. A 529 plan is:
--
--   * an account operated by a state or educational institution, for a
--     DESIGNATED BENEFICIARY, whose EARNINGS are tax-free when spent on
--     qualified education expenses (IRS);
--   * owned and controlled by the account owner, not by the contributor;
--   * gifted into through a code the ACCOUNT OWNER generates and shares
--     (Ugift and the like), which deposits straight into the plan and is
--     invested on receipt;
--   * irrevocable. There is no holding period, no refund and no disbursement
--     step, because there is nothing left to disburse.
--
-- So it is not a rail we forward money along, and it is not escrow. It is a
-- destination we link to. The money never enters our ledger, which means the
-- honest model is a route where chipin holds nothing:
--
--   'external' -- we show the destination, the backer pays the provider, and
--                 the only thing we can honestly record is intent.
--
-- The consequence that matters: a bucket on this route MUST refuse
-- contributions. Otherwise we would capture money for something we then cannot
-- refund, cannot escrow, cannot disburse and cannot prove.
-- ============================================================================

alter type public.chipin_disbursement_route add value if not exists 'external';

alter table public.resource_items
  add column if not exists external_url text;

alter table public.resource_items
  drop constraint if exists resource_items_external_url_shape;

alter table public.resource_items
  add constraint resource_items_external_url_shape check (
    external_url is null
    or (external_url ~ '^https://[^[:space:]]+$' and char_length(external_url) <= 500)
  );

comment on column public.resource_items.external_url is
  'Where a backer goes to give directly, for routes chipin does not process (529 gifting codes).';

-- ----------------------------------------------------------------------------
-- savings leaves vendor_direct for external. A 529 gift is not funds we hold
-- and pay out later, so the old pairing would have let us book an escrow
-- balance that can never legitimately exist.
-- ----------------------------------------------------------------------------
alter table public.resource_items
  drop constraint if exists resource_items_route_matches_kind;

alter table public.resource_items
  add constraint resource_items_route_matches_kind check (
    (gift_kind in ('api_credits', 'compute', 'subscription', 'infrastructure')
       and disbursement_route = 'vendor_direct')
    or
    (gift_kind = 'savings'
       and disbursement_route = 'external'
       and external_url is not null)
    or
    (gift_kind in ('object', 'experience')
       and disbursement_route in ('reimbursement', 'refund_only'))
  );

-- ----------------------------------------------------------------------------
-- The deriving trigger, corrected: savings is external, and an external bucket
-- without a destination is not a gift, it is a promise. Refuse it with a
-- sentence that says what to do rather than a bare constraint violation.
-- ----------------------------------------------------------------------------
create or replace function chipin.guard_item_purpose_kind()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_category public.chipin_preset_category;
begin
  if new.gift_kind is null and new.provider_preset_id is not null then
    select p.category into v_category
    from public.provider_presets p
    where p.id = new.provider_preset_id;

    new.gift_kind := case v_category
      when 'compute'  then 'compute'
      when 'api'      then 'api_credits'
      when 'saas'     then 'subscription'
      when 'database' then 'infrastructure'
      when 'storage'  then 'infrastructure'
      when 'network'  then 'infrastructure'
      else null
    end;
  end if;

  if new.gift_kind is null then
    new.gift_kind := 'infrastructure';
  end if;

  if new.gift_kind = 'savings' then
    new.disbursement_route := 'external';

    if new.external_url is null then
      raise exception 'a savings bucket needs its destination: set external_url to the plan provider gifting link'
        using errcode = '23514';
    end if;

  elsif new.gift_kind in ('api_credits', 'compute', 'subscription', 'infrastructure') then
    new.disbursement_route := 'vendor_direct';

  else
    if new.disbursement_route is null
       or new.disbursement_route not in ('reimbursement', 'refund_only') then
      new.disbursement_route := 'reimbursement';
    end if;
  end if;

  return new;
end;
$$;

-- the destination is part of the purpose, so it freezes with it
create or replace function chipin.guard_item_purpose_frozen()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if (new.gift_kind is distinct from old.gift_kind
      or new.disbursement_route is distinct from old.disbursement_route
      or new.vendor_name is distinct from old.vendor_name
      or new.external_url is distinct from old.external_url
      or new.provider_preset_id is distinct from old.provider_preset_id)
     and exists (
       select 1 from public.contributions c
       where c.item_id = old.id
         and c.status in ('pending', 'paid')
     )
  then
    raise exception 'where an item money can go is frozen once it has backers (item %)', old.id
      using errcode = '23514';
  end if;

  return new;
end;
$$;

-- ----------------------------------------------------------------------------
-- The invariant that actually matters, and it goes on the money table rather
-- than inside start_contribution: no contribution may ever exist for a bucket
-- whose money we do not hold. A trigger holds even if some later code path
-- forgets to ask.
-- ----------------------------------------------------------------------------
create or replace function chipin.guard_no_contribution_to_external()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_route public.chipin_disbursement_route;
  v_kind  public.chipin_gift_kind;
begin
  select i.disbursement_route, i.gift_kind
    into v_route, v_kind
  from public.resource_items i
  where i.id = new.item_id;

  if v_route = 'external' then
    raise exception 'this bucket is funded directly at its destination, so chipin cannot take a contribution for it (item %, %)',
        new.item_id, v_kind
      using errcode = '23514';
  end if;

  return new;
end;
$$;

drop trigger if exists contributions_no_external on public.contributions;
create trigger contributions_no_external
  before insert on public.contributions
  for each row execute function chipin.guard_no_contribution_to_external();

revoke all on function chipin.guard_no_contribution_to_external() from public, anon, authenticated;

-- the shelf shows where the money goes, and whether we hold it
create or replace view chipin.v_item_progress
with (security_invoker = false) as
select
  i.id                                  as item_id,
  i.project_id,
  p.slug                                as project_slug,
  p.title                               as project_title,
  p.status                              as project_status,
  p.currency,
  p.allow_overflow,
  i.position,
  i.title,
  i.description,
  i.unit_label,
  i.unit_scale,
  i.unit_price_minor,
  i.qty_target_scaled,
  i.status                              as item_status,
  coalesce(f.qty_funded_scaled, 0)      as qty_funded_scaled,
  coalesce(f.amount_funded_minor, 0)    as amount_funded_minor,
  coalesce(f.backer_count, 0)           as backer_count,
  greatest(0, i.qty_target_scaled - coalesce(f.qty_funded_scaled, 0)) as qty_remaining_scaled,
  chipin.progress_bp(coalesce(f.qty_funded_scaled, 0), i.qty_target_scaled) as progress_bp,
  chipin.quote_minor(i.unit_price_minor, i.qty_target_scaled, i.unit_scale) as amount_target_minor,
  i.created_at,
  i.updated_at,
  coalesce(r.qty_reserved_scaled, 0)    as qty_reserved_scaled,
  greatest(
    0,
    i.qty_target_scaled - coalesce(f.qty_funded_scaled, 0) - coalesce(r.qty_reserved_scaled, 0)
  )                                     as qty_available_scaled,
  -- whole units, for reading and sorting. Never for money arithmetic.
  i.qty_target_scaled / i.unit_scale              as unit_count_target,
  coalesce(f.qty_funded_scaled, 0) / i.unit_scale as unit_count_funded,
  -- whole units a backer can still buy, rounded up so a half-funded unit
  -- still reads as one unit left to buy
  (
    greatest(
      0,
      i.qty_target_scaled - coalesce(f.qty_funded_scaled, 0) - coalesce(r.qty_reserved_scaled, 0)
    ) + i.unit_scale - 1
  ) / i.unit_scale                                as unit_count_available,
  i.gift_kind,
  i.disbursement_route,
  i.vendor_name,
  -- vendor_direct is only meaningful if we know who the vendor is
  (i.disbursement_route <> 'vendor_direct'
     or i.provider_preset_id is not null
     or i.vendor_name is not null)                   as can_disburse,
  i.external_url,
  -- the honest label: on an external route we hold nothing at all
  (i.disbursement_route <> 'external')                 as chipin_holds_funds
from public.resource_items i
join public.projects p on p.id = i.project_id
left join (
  select
    c.item_id,
    sum(c.qty_scaled)::bigint             as qty_funded_scaled,
    sum(c.amount_minor)::bigint           as amount_funded_minor,
    count(distinct c.contributor_scope)   as backer_count
  from public.contributions c
  where c.status = 'paid'
  group by c.item_id
) f on f.item_id = i.id
left join (
  select
    c.item_id,
    sum(c.qty_scaled)::bigint             as qty_reserved_scaled
  from public.contributions c
  where c.status = 'pending'
    and (c.provider_session_id is not null or c.quote_expires_at > now())
  group by c.item_id
) r on r.item_id = i.id;

create or replace view public.v_item_progress
with (security_invoker = false) as
select *
from chipin.v_item_progress
where project_status <> 'draft';

grant select on public.v_item_progress to anon, authenticated;

create or replace view public.v_project_wishlist
with (security_invoker = false) as
select
  w.project_slug, w.project_title, w.item_id, w.position, w.title, w.description,
  w.unit_label, w.unit_price_minor, w.currency, w.unit_count_target,
  w.unit_count_funded, w.unit_count_available, w.amount_target_minor,
  w.amount_funded_minor, w.progress_bp, w.item_status, w.gift_kind,
  w.disbursement_route, w.vendor_name, w.can_disburse,
  w.external_url, w.chipin_holds_funds
from chipin.v_item_progress w
where w.project_status <> 'draft'
order by w.project_slug, w.position;

grant select on public.v_project_wishlist to anon, authenticated;
