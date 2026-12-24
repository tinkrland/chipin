-- ============================================================================
-- chipin.build :: 0018 :: the bucket model
-- ----------------------------------------------------------------------------
-- The product's defining property, written where it cannot be forgotten:
--
--   An item is a METERED BUCKET, not a gift. Its unit is the smallest thing a
--   backer can buy, so the unit's size IS the funding granularity. A bucket of
--   one unit is a gift wearing a bucket's clothes: it can only be bought whole,
--   which is exactly the all-or-nothing model chipin exists to replace.
--
-- So: at least two units, enforced. The draft fixture in the test suite was
-- itself a one-unit item, which is how the hole was found.
-- ============================================================================

alter table public.resource_items
  drop constraint if exists resource_items_must_be_sliceable;

alter table public.resource_items
  add constraint resource_items_must_be_sliceable
  check (qty_target_scaled > unit_scale);

comment on constraint resource_items_must_be_sliceable on public.resource_items is
  'A bucket needs at least two units, or it cannot be partially funded.';

-- -------------------------------------------------- countable in units -----
-- Progress is stored in scaled units because that is what the money math
-- needs. Backers think in whole units ("one GPU hour"), so expose both.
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
  ) / i.unit_scale                                as unit_count_available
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

-- the public projection keeps its shape, so only the tail of it changes
create or replace view public.v_item_progress
with (security_invoker = false) as
select *
from chipin.v_item_progress
where project_status <> 'draft';

-- ------------------------------------------------------------- the shelf ----
-- What a backer actually reads. One row per bucket, in the order the builder
-- chose, with the unit counts already computed so the client never divides
-- money by anything.
create or replace view public.v_project_wishlist
with (security_invoker = false) as
select
  w.project_slug,
  w.project_title,
  w.item_id,
  w.position,
  w.title,
  w.description,
  w.unit_label,
  w.unit_price_minor,
  w.currency,
  w.unit_count_target,
  w.unit_count_funded,
  w.unit_count_available,
  w.amount_target_minor,
  w.amount_funded_minor,
  w.progress_bp,
  w.item_status
from chipin.v_item_progress w
where w.project_status <> 'draft'
order by w.project_slug, w.position;

comment on view public.v_project_wishlist is
  'The public wishlist: metered buckets in display order, with whole-unit counts.';

grant select on public.v_project_wishlist to anon, authenticated;
