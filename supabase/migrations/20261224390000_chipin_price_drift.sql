-- ============================================================================
-- 0039: a vendor can reprice under a bucket that is already listed
-- ----------------------------------------------------------------------------
-- payee_offers is append-only and the newest row per (payee, resource) wins, so
-- a price change is a new row and an old quote stays explainable. that is right
-- for the price book and wrong for the bucket: an item is costed against the
-- offer once, at listing, and nothing afterwards notices when the world moves.
--
-- the failure is quiet and it is not cosmetic. record_purchase recomputes the
-- cost from the CURRENT offer and refuses a cost above the disbursement, so a
-- bucket funded at last year's price cannot buy the thing it promised. the
-- owner sees a bucket that is full and a purchase that will not record, with no
-- number explaining why.
--
-- so: report the drift, never enforce it. an offer row must never be able to
-- break a bucket that is already listed, and it must not, because refusing a
-- price capture retroactively would make the price book write-only in practice.
-- the repair is an amendment (0037), which is exactly why that had to exist
-- first. this view is what tells the owner to go and make one.
-- ============================================================================

-- the newest offer per payee and resource, which is the one a purchase would use
create or replace view chipin.current_offers
with (security_invoker = false) as
select distinct on (o.payee_slug, o.resource_key)
       o.payee_slug,
       o.resource_key,
       o.unit_label,
       o.unit_price_minor,
       o.unit_charge_minor,
       o.unit_scale,
       o.fee_bps,
       o.fee_min_minor,
       o.tax_bps,
       o.captured_at
  from public.payee_offers o
 order by o.payee_slug, o.resource_key, o.captured_at desc, o.id desc;

comment on view chipin.current_offers is
  'the offer a purchase would use today: newest row per payee and resource.';

revoke all on chipin.current_offers from public, anon, authenticated;
grant select on chipin.current_offers to service_role;

-- what a listed bucket would cost at today's prices, and what it is short
create or replace view public.v_item_price_drift
with (security_invoker = false) as
select d.item_id,
       d.project_id,
       d.project_slug,
       d.title,
       d.status,
       d.unit_label,
       d.unit_scale,
       d.unit_price_minor,
       d.qty_funded_scaled,
       d.escrow_minor,
       d.cheapest_reserve_minor,
       d.funded_reserve_minor,
       d.repriced_at,
       -- what one unit costs now against what the bucket charges for it
       greatest(0, d.cheapest_reserve_minor - d.unit_price_minor) as shortfall_per_unit_minor,
       d.cheapest_reserve_minor > d.unit_price_minor as is_underpriced,
       -- the number that matters: what the money already raised cannot buy
       greatest(0, d.funded_reserve_minor - d.escrow_minor) as funded_shortfall_minor,
       -- an offer captured after the bucket was listed is a reprice it never saw
       d.repriced_at > d.created_at as repriced_since_listing
  from (
    select i.id as item_id,
           i.project_id,
           p.slug as project_slug,
           i.title,
           i.status,
           i.unit_label,
           i.unit_scale,
           i.unit_price_minor,
           i.created_at,
           chipin.qty_funded(i.id) as qty_funded_scaled,
           chipin.item_escrow_minor(i.id) as escrow_minor,
           max(co.captured_at) as repriced_at,
           min(chipin.offer_reserve_minor(
                 co.unit_charge_minor, co.unit_scale, co.fee_bps, co.fee_min_minor,
                 co.tax_bps, i.unit_scale)) as cheapest_reserve_minor,
           min(chipin.offer_reserve_minor(
                 co.unit_charge_minor, co.unit_scale, co.fee_bps, co.fee_min_minor,
                 co.tax_bps, greatest(chipin.qty_funded(i.id), 1))) as funded_reserve_minor
      from public.resource_items i
      join public.projects p on p.id = i.project_id
      join public.item_payees ip on ip.item_id = i.id
      join chipin.current_offers co
        on co.payee_slug = ip.payee_slug
       and co.resource_key = coalesce(i.resource_key, i.unit_label)
     group by i.id, i.project_id, p.slug, i.title, i.status, i.unit_label,
              i.unit_scale, i.unit_price_minor, i.created_at
  ) d;

comment on view public.v_item_price_drift is
  'listed buckets whose payees have repriced, with the money the bucket is short. report only: an offer row must never break a bucket that is already listed.';

revoke all on public.v_item_price_drift from public, anon, authenticated;
grant select on public.v_item_price_drift to anon, authenticated, service_role;

grant execute on function chipin.qty_funded(uuid) to anon, authenticated;
grant execute on function chipin.item_escrow_minor(uuid) to anon, authenticated;
