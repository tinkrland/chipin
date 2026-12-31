-- ============================================================================
-- 0046. an adapter says which categories it can buy
-- ----------------------------------------------------------------------------
-- an adapter is written per payee, but a payee is not one thing. a registrar
-- sells domains and dns, a gpu cloud sells compute and api credits. saying
-- "nebius has an adapter" without saying what that adapter can buy is the same
-- silence 0043 removed one level down: readiness that cannot say ready for what.
--
-- so a payee that has named an adapter may declare the categories that adapter
-- serves. a payee with no adapter cannot declare any, because there is nothing
-- to declare for, and the declarations go when the adapter does.
--
-- what this does not yet do: nothing reads the declaration when claiming,
-- because an item does not reliably carry a category. two of sixty six items
-- have a template slug, so an item's category is mostly unknown and a claim
-- rule built on it would refuse almost everything. the declaration lands first,
-- the claim reads it once the item can say what it is.
-- ============================================================================

create table public.payee_adapter_categories (
  payee_slug text not null references public.payees(slug) on delete cascade,
  category   public.chipin_preset_category not null,
  created_at timestamptz not null default now(),
  primary key (payee_slug, category)
);

alter table public.payee_adapter_categories enable row level security;

create policy "adapter categories are public"
  on public.payee_adapter_categories for select
  to anon, authenticated
  using (true);

grant select on public.payee_adapter_categories to anon, authenticated;
grant all on public.payee_adapter_categories to service_role;

-- a declaration without an adapter is a claim about nothing
create or replace function chipin.guard_adapter_category()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
    select 1 from public.payees p
     where p.slug = new.payee_slug and p.adapter_slug is not null
  ) then
    raise exception 'a payee with no adapter cannot declare categories'
      using errcode = '23514', constraint = 'payee_adapter_categories_needs_adapter';
  end if;
  return new;
end $$;

create trigger payee_adapter_categories_need_adapter
  before insert or update on public.payee_adapter_categories
  for each row execute function chipin.guard_adapter_category();

-- and the declarations go when the adapter does, rather than outliving it
create or replace function chipin.clear_adapter_categories()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.adapter_slug is null and old.adapter_slug is not null then
    delete from public.payee_adapter_categories where payee_slug = new.slug;
  end if;
  return new;
end $$;

create trigger payees_clear_adapter_categories
  after update of adapter_slug on public.payees
  for each row execute function chipin.clear_adapter_categories();

-- who can buy this kind of thing
create or replace function public.payees_serving_category(p_category public.chipin_preset_category)
returns table (payee_slug text, adapter_slug text)
language sql
stable
security definer
set search_path = ''
as $$
  select p.slug, p.adapter_slug
    from public.payee_adapter_categories c
    join public.payees p on p.slug = c.payee_slug
   where c.category = p_category
     and p.adapter_slug is not null
   order by p.slug;
$$;

revoke all on function public.payees_serving_category(public.chipin_preset_category) from public;
grant execute on function public.payees_serving_category(public.chipin_preset_category) to anon, authenticated, service_role;
