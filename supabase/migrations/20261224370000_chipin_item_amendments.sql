-- ============================================================================
-- chipin.build :: 0037 :: a bucket can be amended after it has backers
-- ----------------------------------------------------------------------------
-- guard_item_funding_terms froze unit_price_minor, unit_scale and
-- qty_target_scaled the moment one contribution was paid, which closed the hole
-- of quietly repricing a bucket under people who had already bought into it, and
-- opened a worse one: a builder who mispriced a unit or under-set a target could
-- never correct it. the only exit was to close the bucket and start again, which
-- throws away the backers the correction was for.
--
-- so the terms become amendable, on three rules and one record.
--
--   the unit's SIZE never moves. unit_scale is what every existing contribution
--   was measured against, so changing it silently reinterprets money already
--   taken. that is the one change that is theft rather than bookkeeping.
--
--   the target may move but never below what is already funded, which was
--   already the rule and now applies to amendments as well.
--
--   the price may move either way. it reads like a bigger deal than it is: the
--   purchase cost is recomputed from the offer at fulfilment, never from the
--   item's price, so repricing changes the ask to future backers and the money
--   still needed, not what existing money buys. raising a price and raising a
--   target are the same act, and the target was always allowed to rise.
--
--   and every amendment is recorded and announced. the record is written by a
--   trigger rather than by the RPC, so a change that arrives through PostgREST
--   or psql is logged too. an unlogged amendment is the thing this exists to
--   prevent, and a log the application has to remember to write is not a log.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. the record
-- ----------------------------------------------------------------------------
create table if not exists chipin.item_amendments (
  id         uuid primary key default gen_random_uuid(),
  item_id    uuid not null references public.resource_items (id) on delete restrict,
  amended_by uuid,
  amended_at timestamptz not null default now(),
  reason     text,
  changes    jsonb not null,

  constraint item_amendments_changes_shape
    check (jsonb_typeof(changes) = 'array' and jsonb_array_length(changes) > 0),
  constraint item_amendments_reason_len
    check (reason is null or char_length(btrim(reason)) between 1 and 300)
);

create index if not exists item_amendments_item_idx
  on chipin.item_amendments (item_id, amended_at desc);

comment on table chipin.item_amendments is
  'every change to a bucket''s funding terms, with what it was before. written by trigger, so no path can amend without recording.';

-- a history that can be edited is not a history
create or replace function chipin.forbid_amendment_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'amendments are append-only (amendment %)', old.id
    using errcode = '23514';
end;
$$;

drop trigger if exists item_amendments_append_only on chipin.item_amendments;
create trigger item_amendments_append_only
  before update or delete on chipin.item_amendments
  for each row execute function chipin.forbid_amendment_mutation();

-- ----------------------------------------------------------------------------
-- 2. the rules
-- ----------------------------------------------------------------------------
-- regenerated from the live definition with the freeze relaxed on price and
-- target and kept on scale. the funded verdict check is untouched.
create or replace function chipin.guard_item_funding_terms()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_paid boolean;
begin
  if new.unit_price_minor  is distinct from old.unit_price_minor
  or new.unit_scale        is distinct from old.unit_scale
  or new.qty_target_scaled is distinct from old.qty_target_scaled then

    select exists (
      select 1 from public.contributions
      where item_id = old.id and status = 'paid'
    ) into v_paid;

    -- the size of a unit is what every contribution was measured in. moving it
    -- reinterprets money already taken, so it never moves once anyone has paid.
    if v_paid and new.unit_scale is distinct from old.unit_scale then
      raise exception 'a bucket''s unit size cannot change once it has paid contributions (item %)', old.id
        using errcode = '23514';
    end if;

    if new.qty_target_scaled < chipin.qty_funded(old.id) then
      raise exception 'target cannot be lowered below the quantity already funded'
        using errcode = '23514';
    end if;
  end if;

  -- 'funded' is a system verdict, not an owner opinion.
  if new.status = 'funded' and old.status <> 'funded' then
    if chipin.qty_funded(old.id) < new.qty_target_scaled then
      raise exception 'item cannot be marked funded before its target is met'
        using errcode = '23514';
    end if;
  end if;

  return new;
end;
$$;

-- ----------------------------------------------------------------------------
-- 3. the record is written by the change, not by the caller
-- ----------------------------------------------------------------------------
create or replace function chipin.log_item_amendment()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_changes jsonb := '[]'::jsonb;
begin
  if new.title is distinct from old.title then
    v_changes := v_changes || jsonb_build_array(
      jsonb_build_object('field', 'title', 'from', old.title, 'to', new.title));
  end if;
  if new.description is distinct from old.description then
    v_changes := v_changes || jsonb_build_array(
      jsonb_build_object('field', 'description', 'from', old.description, 'to', new.description));
  end if;
  if new.unit_price_minor is distinct from old.unit_price_minor then
    v_changes := v_changes || jsonb_build_array(
      jsonb_build_object('field', 'unit_price_minor', 'from', old.unit_price_minor, 'to', new.unit_price_minor));
  end if;
  if new.qty_target_scaled is distinct from old.qty_target_scaled then
    v_changes := v_changes || jsonb_build_array(
      jsonb_build_object('field', 'qty_target_scaled', 'from', old.qty_target_scaled, 'to', new.qty_target_scaled));
  end if;

  -- a status change is a verdict, not an amendment, and is not logged here
  if jsonb_array_length(v_changes) = 0 then
    return new;
  end if;

  insert into chipin.item_amendments (item_id, amended_by, reason, changes)
  values (new.id, auth.uid(), nullif(btrim(current_setting('chipin.amend_reason', true)), ''), v_changes);

  perform chipin.emit_event(
    'item.amended',
    'resource_item',
    new.id,
    jsonb_build_object(
      'project_id', new.project_id,
      'changes', v_changes,
      'qty_funded_scaled', chipin.qty_funded(new.id),
      'qty_target_scaled', new.qty_target_scaled
    )
  );

  return new;
end;
$$;

drop trigger if exists resource_items_log_amendment on public.resource_items;
create trigger resource_items_log_amendment
  after update on public.resource_items
  for each row execute function chipin.log_item_amendment();

-- ----------------------------------------------------------------------------
-- 4. the owner-facing path
-- ----------------------------------------------------------------------------
-- a convenience, not the enforcement. it validates that the patch only names
-- fields that may move, and the trigger above does the rest whatever path the
-- change takes.
create or replace function public.amend_item(
  p_item_id uuid,
  p_patch   jsonb,
  p_reason  text default null
)
returns public.resource_items
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid    uuid := auth.uid();
  v_owner  uuid;
  v_row    public.resource_items;
  v_before public.resource_items;
  v_key    text;
  v_reason text := nullif(btrim(p_reason), '');
begin
  if p_patch is null or jsonb_typeof(p_patch) <> 'object' then
    raise exception 'an amendment is an object of fields to change' using errcode = '22023';
  end if;

  -- an empty patch would return the row unchanged and look like a success, and
  -- a caller that thinks it changed something when it did not is worse off than
  -- one that got an error
  if p_patch = '{}'::jsonb then
    raise exception 'an amendment must name at least one field to change' using errcode = '22023';
  end if;

  select i.* into v_before
  from public.resource_items i
  where i.id = p_item_id
  for update;

  if v_before.id is null then
    raise exception 'resource item not found' using errcode = 'P0002';
  end if;

  select p.owner_id into v_owner from public.projects p where p.id = v_before.project_id;

  if v_uid is null then
    perform chipin.require_service_role();
  elsif v_uid <> v_owner then
    raise exception 'only the project owner can amend a bucket' using errcode = '42501';
  end if;

  if v_before.status = 'fulfilled' then
    raise exception 'bucket % is fulfilled: the money is spent and its terms are history', p_item_id
      using errcode = '22023';
  end if;

  -- naming a field that cannot move is a mistake worth refusing loudly, rather
  -- than applying half a patch and reporting success
  for v_key in select jsonb_object_keys(p_patch) loop
    if v_key not in ('title', 'description', 'unit_price_minor', 'qty_target_scaled') then
      raise exception 'a bucket amendment cannot change %', v_key using errcode = '22023';
    end if;
  end loop;

  if p_patch ? 'unit_price_minor' and (p_patch->>'unit_price_minor')::bigint <= 0 then
    raise exception 'a unit price must be positive' using errcode = '22023';
  end if;
  if p_patch ? 'qty_target_scaled' and (p_patch->>'qty_target_scaled')::bigint <= 0 then
    raise exception 'a target must be positive' using errcode = '22023';
  end if;

  perform set_config('chipin.amend_reason', coalesce(v_reason, ''), true);

  update public.resource_items
     set title            = coalesce(p_patch->>'title', title),
         description      = case when p_patch ? 'description'
                                 then nullif(btrim(p_patch->>'description'), '')
                                 else description end,
         unit_price_minor = coalesce((p_patch->>'unit_price_minor')::bigint, unit_price_minor),
         qty_target_scaled = coalesce((p_patch->>'qty_target_scaled')::bigint, qty_target_scaled)
   where id = p_item_id
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function public.amend_item(uuid, jsonb, text) from public;
grant execute on function public.amend_item(uuid, jsonb, text) to authenticated, service_role;

comment on function public.amend_item(uuid, jsonb, text) is
  'changes a bucket''s title, description, price or target. the log and the event are written by trigger, so this function is convenience rather than enforcement.';

-- ----------------------------------------------------------------------------
-- 5. the history, where a backer can see it
-- ----------------------------------------------------------------------------
create or replace view public.v_item_amendments
with (security_invoker = false) as
select
  a.id            as amendment_id,
  a.item_id,
  i.project_id,
  i.title         as item_title,
  a.amended_at,
  a.amended_by,
  a.reason,
  a.changes
from chipin.item_amendments a
join public.resource_items i on i.id = a.item_id
join public.projects p on p.id = i.project_id
where p.status <> 'draft';

comment on view public.v_item_amendments is
  'what a bucket used to promise, and what it promises now. public on live projects, because a change to the ask is a backer''s business.';

grant select on public.v_item_amendments to anon, authenticated, service_role;

revoke all on function chipin.forbid_amendment_mutation() from public;
revoke all on function chipin.log_item_amendment() from public;
