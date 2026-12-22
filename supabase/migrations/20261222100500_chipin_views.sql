-- ============================================================================
-- chipin.build :: 0006 :: progress views
-- ----------------------------------------------------------------------------
-- Progress is DERIVED, never stored. There is no "funded_cents" column on an
-- item to drift out of sync with reality: a refund, a failed capture or a
-- manual correction cannot leave a stale number behind.
--
-- The aggregation lives once, in chipin.v_item_progress. The public view is a
-- filtered projection of it, so the maths can never diverge between the
-- owner dashboard and the public page.
-- ============================================================================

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
  i.updated_at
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
) f on f.item_id = i.id;

comment on view chipin.v_item_progress is
  'Single source of truth for funding progress. Contains no personal data.';

create or replace view public.v_item_progress
with (security_invoker = false) as
select *
from chipin.v_item_progress
where project_status <> 'draft';

comment on view public.v_item_progress is
  'Public funding progress for published projects. Safe for anon reads.';

create or replace view chipin.v_project_summary
with (security_invoker = false) as
select
  p.id                                        as project_id,
  p.owner_id,
  p.slug,
  p.title,
  p.status,
  p.currency,
  p.allow_overflow,
  count(i.item_id)                            as item_count,
  count(i.item_id) filter (where i.item_status = 'funded') as items_funded,
  coalesce(sum(i.amount_target_minor), 0)::bigint  as amount_target_minor,
  coalesce(sum(i.amount_funded_minor), 0)::bigint  as amount_funded_minor,
  chipin.progress_bp(
    coalesce(sum(i.qty_funded_scaled), 0)::bigint,
    coalesce(sum(i.qty_target_scaled), 0)::bigint
  )                                           as progress_bp,
  coalesce(max(b.backer_count), 0)            as backer_count,
  p.published_at,
  p.created_at,
  p.updated_at
from public.projects p
left join chipin.v_item_progress i on i.project_id = p.id
left join (
  select c.project_id, count(distinct c.contributor_scope) as backer_count
  from public.contributions c
  where c.status = 'paid'
  group by c.project_id
) b on b.project_id = p.id
group by p.id, p.owner_id, p.slug, p.title, p.status, p.currency,
         p.allow_overflow, p.published_at, p.created_at, p.updated_at;

create or replace view public.v_project_summary
with (security_invoker = false) as
select *
from chipin.v_project_summary
where status <> 'draft';

-- Reconciliation view. For every currency, the sum of balance_minor across all
-- accounts must be exactly 0. If it ever isn't, money is missing.
create or replace view chipin.v_account_balances
with (security_invoker = false) as
select
  e.currency,
  e.account_code,
  sum(case when e.direction = 'debit'  then e.amount_minor else 0 end) as debit_minor,
  sum(case when e.direction = 'credit' then e.amount_minor else 0 end) as credit_minor,
  sum(case when e.direction = 'credit' then e.amount_minor else -e.amount_minor end) as balance_minor
from chipin.ledger_entries e
group by e.currency, e.account_code;

-- ============================================================================
-- RPC: item_progress
-- ----------------------------------------------------------------------------
-- Detail-page read. Owners can see their drafts; everyone else sees published
-- items only. Same numbers as the public view, by construction.
-- ============================================================================
create or replace function public.item_progress(p_item_id uuid)
returns setof public.v_item_progress
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_status public.chipin_project_status;
begin
  select p.owner_id, p.status
    into v_owner, v_status
  from public.resource_items i
  join public.projects p on p.id = i.project_id
  where i.id = p_item_id;

  if v_owner is null then
    raise exception 'resource item not found' using errcode = 'P0002';
  end if;

  if v_status = 'draft' and (auth.uid() is null or auth.uid() <> v_owner) then
    raise exception 'project is not published' using errcode = '42501';
  end if;

  -- Authorisation is settled above, so read the unfiltered aggregate: this is
  -- what lets an owner watch progress on their own draft.
  return query
    select * from chipin.v_item_progress where item_id = p_item_id;
end;
$$;
