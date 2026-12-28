-- ============================================================================
-- chipin.build :: 0038 :: the ask can move, and the verdict follows it
-- ----------------------------------------------------------------------------
-- two things, both from the same conversation.
--
-- first, a bug in 0037 that the owner spotted from the product side: "even if
-- your target hit, you can realize with gpu etc. you need more hours to train".
-- raising the target on a bucket that had already reached it left the bucket
-- 'funded', and a funded bucket refuses contributions, so the owner had just
-- raised the ask on something nobody could pay into. the target could move and
-- the verdict did not follow it.
--
-- so the verdict now follows the arithmetic: when the target moves on a bucket
-- that is open or funded, the status is re-derived from what is actually funded.
-- more hours needed means open again, and putting the target back under the
-- money means funded again. closed and fulfilled are untouched, because those
-- are decisions rather than arithmetic.
--
-- second, the same amendment pattern one level up. a registry's deadline lives
-- on the project, so extending it after gifts are in was still impossible. it is
-- now amendable, recorded and announced the same way, with one rule that matters:
-- a registry whose date has already passed cannot be given a new one. its buckets
-- were closed by the clock, and moving the date forward would not reopen them, so
-- the amendment would look like a revival and be a lie. that is a new registry.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. the verdict follows the ask
-- ----------------------------------------------------------------------------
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

  -- and it is a verdict that follows the ask. a bucket that reached its target
  -- and then needed more is open again, because the money it has is no longer
  -- enough for the thing it promises. closed and fulfilled are decisions, not
  -- arithmetic, so they are left alone.
  if new.qty_target_scaled is distinct from old.qty_target_scaled
     and old.status in ('open', 'funded')
  then
    new.status := case
      when chipin.qty_funded(old.id) >= new.qty_target_scaled then 'funded'
      else 'open'
    end;
  end if;

  return new;
end;
$$;

-- ----------------------------------------------------------------------------
-- 2. the project's own terms
-- ----------------------------------------------------------------------------
create table if not exists chipin.project_amendments (
  id         uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects (id) on delete restrict,
  amended_by uuid,
  amended_at timestamptz not null default now(),
  reason     text,
  changes    jsonb not null,

  constraint project_amendments_changes_shape
    check (jsonb_typeof(changes) = 'array' and jsonb_array_length(changes) > 0),
  constraint project_amendments_reason_len
    check (reason is null or char_length(btrim(reason)) between 1 and 300)
);

create index if not exists project_amendments_project_idx
  on chipin.project_amendments (project_id, amended_at desc);

comment on table chipin.project_amendments is
  'every change to a chipin''s own terms, written by trigger so no path can amend without recording.';

create or replace function chipin.forbid_project_amendment_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'project amendments are append-only (amendment %)', old.id
    using errcode = '23514';
end;
$$;

drop trigger if exists project_amendments_append_only on chipin.project_amendments;
create trigger project_amendments_append_only
  before update or delete on chipin.project_amendments
  for each row execute function chipin.forbid_project_amendment_mutation();

create or replace function chipin.log_project_amendment()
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
  if new.tagline is distinct from old.tagline then
    v_changes := v_changes || jsonb_build_array(
      jsonb_build_object('field', 'tagline', 'from', old.tagline, 'to', new.tagline));
  end if;
  if new.description is distinct from old.description then
    v_changes := v_changes || jsonb_build_array(
      jsonb_build_object('field', 'description', 'from', old.description, 'to', new.description));
  end if;
  if new.ends_at is distinct from old.ends_at then
    v_changes := v_changes || jsonb_build_array(
      jsonb_build_object('field', 'ends_at',
                         'from', old.ends_at, 'to', new.ends_at));
  end if;

  -- status is a verdict and publication is not an amendment
  if jsonb_array_length(v_changes) = 0 then
    return new;
  end if;

  insert into chipin.project_amendments (project_id, amended_by, reason, changes)
  values (new.id, auth.uid(), nullif(btrim(current_setting('chipin.amend_reason', true)), ''), v_changes);

  perform chipin.emit_event(
    'project.amended',
    'project',
    new.id,
    jsonb_build_object(
      'changes', v_changes,
      'ends_at', new.ends_at,
      'kind', new.kind
    )
  );

  return new;
end;
$$;

drop trigger if exists projects_log_amendment on public.projects;
create trigger projects_log_amendment
  after update on public.projects
  for each row execute function chipin.log_project_amendment();

-- ----------------------------------------------------------------------------
-- 3. the owner-facing path
-- ----------------------------------------------------------------------------
create or replace function public.amend_project(
  p_project_id uuid,
  p_patch      jsonb,
  p_reason     text default null
)
returns public.projects
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid      uuid := auth.uid();
  v_owner    uuid;
  v_before   public.projects;
  v_row      public.projects;
  v_key      text;
  v_ends     date;
  v_reason   text := nullif(btrim(p_reason), '');
begin
  if p_patch is null or jsonb_typeof(p_patch) <> 'object' then
    raise exception 'an amendment is an object of fields to change' using errcode = '22023';
  end if;
  if p_patch = '{}'::jsonb then
    raise exception 'an amendment must name at least one field to change' using errcode = '22023';
  end if;

  select p.* into v_before from public.projects p where p.id = p_project_id for update;

  if v_before.id is null then
    raise exception 'project not found' using errcode = 'P0002';
  end if;

  v_owner := v_before.owner_id;

  if v_uid is null then
    perform chipin.require_service_role();
  elsif v_uid <> v_owner then
    raise exception 'only the project owner can amend a chipin' using errcode = '42501';
  end if;

  for v_key in select jsonb_object_keys(p_patch) loop
    if v_key not in ('title', 'tagline', 'description', 'ends_at') then
      raise exception 'a chipin amendment cannot change %', v_key using errcode = '22023';
    end if;
  end loop;

  if p_patch ? 'ends_at' then
    if v_before.kind = 'project' then
      raise exception 'a project chipin has no end date to move' using errcode = '22023';
    end if;

    v_ends := (p_patch->>'ends_at')::date;

    if v_ends < current_date then
      raise exception 'a registry cannot be given a date that has already passed' using errcode = '22023';
    end if;

    -- once the clock has closed the buckets, a later date would look like a
    -- revival and reopen nothing. that is a new registry, not an amendment.
    if v_before.ends_at is not null and v_before.ends_at < current_date then
      raise exception 'registry % has already ended, so its date cannot be moved: closing is terminal, start a new registry',
        v_before.slug using errcode = '22023';
    end if;
  end if;

  perform set_config('chipin.amend_reason', coalesce(v_reason, ''), true);

  update public.projects
     set title       = coalesce(p_patch->>'title', title),
         tagline     = case when p_patch ? 'tagline'
                            then nullif(btrim(p_patch->>'tagline'), '')
                            else tagline end,
         description = case when p_patch ? 'description'
                            then nullif(btrim(p_patch->>'description'), '')
                            else description end,
         ends_at     = coalesce((p_patch->>'ends_at')::date, ends_at)
   where id = p_project_id
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function public.amend_project(uuid, jsonb, text) from public;
grant execute on function public.amend_project(uuid, jsonb, text) to authenticated, service_role;

comment on function public.amend_project(uuid, jsonb, text) is
  'changes a chipin''s title, tagline, description or registry deadline. the log and the event are written by trigger, so this is convenience rather than enforcement.';

-- ----------------------------------------------------------------------------
-- 4. the history
-- ----------------------------------------------------------------------------
create or replace view public.v_project_amendments
with (security_invoker = false) as
select
  a.id         as amendment_id,
  a.project_id,
  p.slug       as project_slug,
  p.kind,
  a.amended_at,
  a.amended_by,
  a.reason,
  a.changes
from chipin.project_amendments a
join public.projects p on p.id = a.project_id
where p.status <> 'draft';

comment on view public.v_project_amendments is
  'what a chipin used to promise, and what it promises now. public on published chipins.';

grant select on public.v_project_amendments to anon, authenticated, service_role;

revoke all on function chipin.forbid_project_amendment_mutation() from public;
revoke all on function chipin.log_project_amendment() from public;
