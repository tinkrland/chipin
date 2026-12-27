-- ============================================================================
-- chipin.build :: 0032 :: a bucket has an exit
--
-- the status enum has carried 'closed' since 0001 and nothing ever set it, so a
-- bucket had no way to stop: it was open, or funded, or fulfilled, forever. a
-- registry whose date passed, or whose target turned out to be unreachable,
-- stayed on the shelf taking money it could not spend.
--
-- closing is about FUNDING, not about spending. it says "stop taking money and
-- stop promising the target". what was collected is still real money in the
-- item's escrow and can still be spent or refunded, which is why closing does
-- not itself refund anybody: a bucket that reached 60% of its hours is worth
-- buying 60% of, and only the owner can decide that. the refund queue below is
-- how they see what is owed if they decide the other way.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. the closure is recorded, and it stays recorded
-- ----------------------------------------------------------------------------
alter table public.resource_items
  add column if not exists closed_at timestamptz,
  add column if not exists close_reason text;

alter table public.resource_items
  drop constraint if exists resource_items_close_reason_len;
alter table public.resource_items
  add constraint resource_items_close_reason_len
  check (close_reason is null or char_length(btrim(close_reason)) between 1 and 300);

-- one direction only: a bucket that was closed and then fulfilled keeps its
-- closed_at, because that is what happened. the other direction is the one that
-- matters, a bucket cannot claim to be closed without saying when.
alter table public.resource_items
  drop constraint if exists resource_items_closure_coherent;
alter table public.resource_items
  add constraint resource_items_closure_coherent
  check (status <> 'closed' or closed_at is not null);

comment on column public.resource_items.closed_at is
  'when funding ended. kept after fulfilment, because a closed bucket can still be spent.';
comment on column public.resource_items.close_reason is
  'why funding ended, in the owner''s words. optional, shown on the shelf.';

-- ----------------------------------------------------------------------------
-- 2. a closed bucket can still be spent
-- ----------------------------------------------------------------------------
-- fulfilment used to require 'funded'. that made closing a trap: stop a bucket
-- at 60% and the 60% you raised could never leave, because the only exits were
-- fulfilment (refused) or refunding everybody. what fulfilment should require is
-- that something was funded and that there is proof, not that the target was hit.

CREATE OR REPLACE FUNCTION chipin.guard_item_fulfilment()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  -- fulfilled is terminal: the money is spent, so a later refund cannot quietly
  -- reopen a bucket whose funds have already gone to a vendor
  if old.status = 'fulfilled' and new.status <> 'fulfilled' then
    raise exception 'a fulfilled bucket cannot be reopened (item %)', old.id
      using errcode = '23514';
  end if;

  if new.status = 'fulfilled' and old.status <> 'fulfilled' then
    -- funded, or closed with something in it. closing stops funding; it does not
    -- stop spending, or a bucket stopped at 60% could never use the 60%.
    if old.status not in ('funded', 'closed') then
      raise exception 'only a funded or closed bucket can be fulfilled (item % is %)', old.id, old.status
        using errcode = '23514';
    end if;

    if old.status = 'closed' and chipin.qty_funded(old.id) <= 0 then
      raise exception 'a closed bucket with nothing funded has nothing to spend (item %)', old.id
        using errcode = '23514';
    end if;

    if not exists (select 1 from chipin.item_proofs p where p.item_id = old.id) then
      raise exception 'fulfilment needs proof: attach a receipt before marking item % spent', old.id
        using errcode = '23514';
    end if;
  end if;

  return new;
end;
$function$;

-- ----------------------------------------------------------------------------
-- 3. closing
-- ----------------------------------------------------------------------------
create or replace function public.close_item(
  p_item_id uuid,
  p_reason  text default null
)
returns public.resource_items
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid      uuid := auth.uid();
  v_owner    uuid;
  v_row      public.resource_items;
  v_reason   text := nullif(btrim(p_reason), '');
  v_released integer := 0;
begin
  select i.* into v_row
  from public.resource_items i
  where i.id = p_item_id
  for update;

  if v_row.id is null then
    raise exception 'resource item not found' using errcode = 'P0002';
  end if;

  select p.owner_id into v_owner
  from public.projects p
  where p.id = v_row.project_id;

  if v_uid is null then
    perform chipin.require_service_role();
  elsif v_uid <> v_owner then
    raise exception 'only the project owner can close a bucket' using errcode = '42501';
  end if;

  -- closing twice is a retry, not an error, and it must not emit twice
  if v_row.status = 'closed' then
    return v_row;
  end if;

  if v_row.status = 'fulfilled' then
    raise exception 'bucket % is already fulfilled: the money is spent, so there is nothing to close',
      p_item_id using errcode = '22023';
  end if;

  -- money already promised to a purchase is not ours to stop. cancel that first,
  -- which returns it to the item, and then closing is safe.
  if exists (
    select 1 from chipin.disbursements d
    where d.item_id = p_item_id and d.status = 'requested'
  ) then
    raise exception 'a purchase is in flight for bucket %: fail the disbursement before closing it',
      p_item_id using errcode = '22023';
  end if;

  -- a hold with no checkout session is ours to release now, and releasing it
  -- returns the capacity immediately. one with a session belongs to stripe until
  -- it expires or the worker cancels it, so it is left alone: if it captures
  -- after the close the money lands in escrow and shows up in the refund queue,
  -- which is honest, and guessing that it will never capture is not.
  update public.contributions
     set status = 'expired'
   where item_id = p_item_id
     and status = 'pending'
     and provider_session_id is null;

  get diagnostics v_released = row_count;

  update public.resource_items
     set status = 'closed', closed_at = now(), close_reason = v_reason
   where id = p_item_id
  returning * into v_row;

  perform chipin.emit_event(
    'item.closed',
    'resource_item',
    p_item_id,
    jsonb_build_object(
      'project_id',        v_row.project_id,
      'qty_funded_scaled', chipin.qty_funded(p_item_id),
      'qty_target_scaled', v_row.qty_target_scaled,
      'released_holds',    v_released,
      'reason',            v_reason
    )
  );

  return v_row;
end;
$$;

revoke all on function public.close_item(uuid, text) from public;
grant execute on function public.close_item(uuid, text) to authenticated, service_role;

comment on function public.close_item(uuid, text) is
  'ends funding on a bucket. idempotent, releases sessionless holds, refuses while a purchase is in flight, and refunds nobody: what was raised can still be spent or refunded.';

-- ----------------------------------------------------------------------------
-- 4. what a closed bucket is holding, and who it owes
-- ----------------------------------------------------------------------------
-- the operator screen: one row per closed bucket. no backer identity, so this
-- one is safe to show on a live project.
create or replace view public.v_item_closure
with (security_invoker = false) as
select
  i.id                                                        as item_id,
  i.project_id,
  p.slug                                                      as project_slug,
  p.title                                                     as project_title,
  i.title,
  i.unit_label,
  i.unit_scale,
  i.qty_target_scaled,
  chipin.qty_funded(i.id)                                     as qty_funded_scaled,
  coalesce(paid.total_minor, 0)                               as paid_minor,
  coalesce(paid.refunded_minor, 0)                            as refunded_minor,
  coalesce(paid.total_minor, 0) - coalesce(paid.refunded_minor, 0) as outstanding_minor,
  chipin.item_escrow_minor(i.id)                              as escrow_minor,
  i.closed_at,
  i.close_reason
from public.resource_items i
join public.projects p on p.id = i.project_id
left join lateral (
  select
    sum(c.amount_minor) filter (where c.status in ('paid', 'refunded')) as total_minor,
    sum(c.amount_minor) filter (where c.status = 'refunded')            as refunded_minor
  from public.contributions c
  where c.item_id = i.id
) paid on true
where i.status = 'closed'
  and p.status <> 'draft';

comment on view public.v_item_closure is
  'closed buckets with what they raised, what has been refunded, and what is still in escrow.';

-- the refund queue: exactly the rows refund_contribution can act on. it carries
-- backer identity, so it is service_role only, which is also the only role that
-- may call refund_contribution.
create or replace view public.v_item_refund_due
with (security_invoker = false) as
select
  c.id                as contribution_id,
  c.item_id,
  c.project_id,
  c.contributor_id,
  c.contributor_email,
  c.is_anonymous,
  c.amount_minor,
  c.currency,
  c.paid_at,
  i.title             as item_title,
  i.closed_at,
  chipin.item_escrow_minor(i.id) as item_escrow_minor
from public.contributions c
join public.resource_items i on i.id = c.item_id
where i.status = 'closed'
  and c.status = 'paid';

comment on view public.v_item_refund_due is
  'paid contributions on a closed bucket, one row per refund still owed. service_role only, because it carries backer identity and because refund_contribution is the only way to discharge it.';

revoke all on public.v_item_closure from anon, authenticated;
grant select on public.v_item_closure to anon, authenticated;
revoke all on public.v_item_refund_due from anon, authenticated;
grant select on public.v_item_refund_due to service_role;
