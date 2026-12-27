-- ============================================================================
-- chipin.build :: 0035 :: a registry chipin ends, a project chipin does not
-- ----------------------------------------------------------------------------
-- the two surfaces shared one table from 0022 and were told apart only by a
-- label. that is fine for storage and useless for behaviour: a project chipin
-- funds a build for as long as the build takes, and a registry chipin is an
-- occasion with a date after which taking money is just taking money.
--
-- so the separating fact is time. a registry chipin has an end date and a
-- project chipin does not, and that one column decides three things: a registry
-- cannot be published after it has already ended, it stops accepting money on
-- its own when the day passes, and the shelf can say how long is left.
--
-- what is deliberately NOT split here: what a bucket may be. an event registry
-- whose gifts fund what the maker actually makes is the product, so a compute
-- bucket in a registry is not a mistake to forbid. the split is when, not what.
-- ============================================================================

alter table public.projects
  add column if not exists ends_at date;

comment on column public.projects.ends_at is
  'the last day a registry chipin accepts money. null for a project chipin, which has no end.';

-- ----------------------------------------------------------------------------
-- 1. the split, as a constraint rather than a convention
-- ----------------------------------------------------------------------------
alter table public.projects
  drop constraint if exists projects_registry_ends;

alter table public.projects
  add constraint projects_registry_ends
  check (
    case kind
      when 'project' then ends_at is null
      else ends_at is not null
    end
  );

comment on constraint projects_registry_ends on public.projects is
  'a registry chipin (event, personal) is time-boxed; a project chipin is not.';

-- a date in the past is not a deadline, so a live registry cannot carry one
create or replace function chipin.guard_registry_ends()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status <> 'draft' and new.ends_at is not null and new.ends_at < current_date then
    raise exception 'registry % cannot be live after it has ended (% is in the past)',
      new.slug, new.ends_at
      using errcode = '23514';
  end if;

  return new;
end;
$$;

drop trigger if exists projects_registry_ends_future on public.projects;
create trigger projects_registry_ends_future
  before insert or update of ends_at, status, kind
  on public.projects
  for each row execute function chipin.guard_registry_ends();

-- ----------------------------------------------------------------------------
-- 2. the end of a registry, without a human remembering
-- ----------------------------------------------------------------------------
-- 0032 gave a bucket an exit but only by hand. a registry knows its own date, so
-- the exit is due rather than decided. this reuses close_item so there is one
-- definition of what closing means: stop funding, release sessionless holds,
-- move no money, refund nobody.
create or replace function public.close_due_registries(p_limit integer default 50)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row   record;
  v_count integer := 0;
begin
  perform chipin.require_service_role();

  for v_row in
    select i.id, p.ends_at
    from public.resource_items i
    join public.projects p on p.id = i.project_id
    where p.kind <> 'project'
      and p.ends_at is not null
      and p.ends_at < current_date
      and i.status in ('open', 'funded')
    order by p.ends_at, i.position
    limit greatest(1, coalesce(p_limit, 50))
  loop
    -- one bucket whose money is already promised must not stop the others from
    -- closing: the purchase is a fact, and it is the caller's to fail
    begin
      perform public.close_item(v_row.id, 'registry ended ' || v_row.ends_at::text);
      v_count := v_count + 1;
    exception when others then
      null;
    end;
  end loop;

  return v_count;
end;
$$;

comment on function public.close_due_registries(integer) is
  'closes the open buckets of every registry chipin whose end date has passed. service_role only.';

revoke all on function public.close_due_registries(integer) from public;
grant execute on function public.close_due_registries(integer) to service_role;

-- ----------------------------------------------------------------------------
-- 3. the shelf can say which surface it is and how long is left
-- ----------------------------------------------------------------------------
drop view if exists public.v_registry;

create view public.v_registry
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
  p.published_at,
  p.ends_at,
  case when p.ends_at is null then null else (p.ends_at - current_date) end as days_left,
  coalesce(p.ends_at < current_date, false) as is_due
from public.projects p
where p.status <> 'draft';

comment on view public.v_registry is
  'a chipin as the shelf sees it: project kind or registry kind, and for a registry how long is left.';

grant select on public.v_registry to anon, authenticated, service_role;
