-- ============================================================================
-- chipin.build :: 0022 :: the designated beneficiary
-- ----------------------------------------------------------------------------
-- The owner's correction: a 529 is LISTED ON THE REGISTRY BY THE PERSON WHO
-- OWNS IT. The student lists their own plan; at a baby shower the parent lists
-- it for the child. So the destination is never a third party, and the risk I
-- flagged in 0021 ("we cannot verify the link belongs to the beneficiary") was
-- the wrong worry: the host IS the account owner. The residual risk is a typo
-- in a code, not diversion.
--
-- What that actually exposes is a missing concept. A registry has two people in
-- it, and the schema only has one:
--
--   owner_id          who runs the registry        (the host)
--   beneficiary       who the gift is for          (the child, the student)
--
-- They coincide for "creator's birthday" and diverge for a baby shower, which
-- is exactly the case the owner named. And a 529 has a DESIGNATED BENEFICIARY
-- by law, so a savings bucket that names nobody is not a smaller version of a
-- savings bucket, it is a broken one.
-- ============================================================================

do $$ begin
  create type public.chipin_registry_kind as enum ('project', 'event', 'personal');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.chipin_beneficiary_kind as enum ('self', 'child', 'person', 'cause');
exception when duplicate_object then null; end $$;

alter table public.projects
  add column if not exists kind public.chipin_registry_kind not null default 'project',
  add column if not exists beneficiary_kind public.chipin_beneficiary_kind not null default 'self',
  add column if not exists beneficiary_name text;

alter table public.projects
  drop constraint if exists projects_beneficiary_name_len;

alter table public.projects
  add constraint projects_beneficiary_name_len
  check (beneficiary_name is null
         or char_length(btrim(beneficiary_name)) between 1 and 120);

alter table public.projects
  drop constraint if exists projects_beneficiary_consistency;

-- 'self' needs no name because the owner is the answer; anything else does,
-- otherwise a gift is addressed to nobody
alter table public.projects
  add constraint projects_beneficiary_consistency
  check (beneficiary_kind = 'self' or beneficiary_name is not null);

comment on column public.projects.beneficiary_kind is
  'Who the registry is for, when that is not the person running it.';
comment on column public.projects.beneficiary_name is
  'Named for non-self beneficiaries, and required for any savings bucket: a 529 has a designated beneficiary by law.';

create index if not exists projects_kind_idx on public.projects (kind, status);

-- ----------------------------------------------------------------------------
-- A savings bucket must name its designated beneficiary. This is the one place
-- the constraint comes from law rather than taste: the plan names a person, so
-- a registry collecting for a plan has to say who it is for.
-- ----------------------------------------------------------------------------
create or replace function chipin.guard_savings_needs_beneficiary()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_beneficiary text;
  v_kind        public.chipin_beneficiary_kind;
begin
  if new.gift_kind <> 'savings' then
    return new;
  end if;

  select p.beneficiary_name, p.beneficiary_kind
    into v_beneficiary, v_kind
  from public.projects p
  where p.id = new.project_id;

  if v_beneficiary is null then
    raise exception 'a savings bucket needs a designated beneficiary: name who the plan is for before listing it (item %)', new.id
      using errcode = '23514';
  end if;

  return new;
end;
$$;

drop trigger if exists resource_items_savings_beneficiary on public.resource_items;
create trigger resource_items_savings_beneficiary
  before insert or update of gift_kind, project_id on public.resource_items
  for each row execute function chipin.guard_savings_needs_beneficiary();

-- ----------------------------------------------------------------------------
-- A registry that is not a project has no build to log. Letting an event
-- registry accumulate build logs would quietly make it a project with a
-- different label.
-- ----------------------------------------------------------------------------
create or replace function chipin.guard_build_log_needs_project()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_kind public.chipin_registry_kind;
begin
  select p.kind into v_kind
  from public.projects p
  where p.id = new.project_id;

  if v_kind is distinct from 'project' then
    raise exception 'build logs belong to projects, not to a % registry', v_kind
      using errcode = '23514';
  end if;

  return new;
end;
$$;

drop trigger if exists build_logs_need_project on public.build_logs;
create trigger build_logs_need_project
  before insert on public.build_logs
  for each row execute function chipin.guard_build_log_needs_project();

revoke all on function chipin.guard_savings_needs_beneficiary() from public, anon, authenticated;
revoke all on function chipin.guard_build_log_needs_project() from public, anon, authenticated;

-- ----------------------------------------------------------------------------
-- The header a registry page needs: who runs it and who it is for.
-- ----------------------------------------------------------------------------
create or replace view public.v_registry
with (security_invoker = false) as
select
  p.slug,
  p.title,
  p.tagline,
  p.kind,
  p.beneficiary_kind,
  p.beneficiary_name,
  p.currency,
  p.status,
  p.published_at
from public.projects p
where p.status <> 'draft';

grant select on public.v_registry to anon, authenticated;
