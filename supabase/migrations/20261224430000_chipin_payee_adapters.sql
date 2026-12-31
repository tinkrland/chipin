-- ============================================================================
-- 0043. a payee names the adapter that buys for it
-- ----------------------------------------------------------------------------
-- the worker's adapter registry has been empty since 0026, so every vendor
-- purchase reports the same thing: nothing can buy anywhere. that is true and
-- useless. it cannot say which vendors are waiting, because the schema had no
-- place to record that a payee had an adapter at all, so "no adapter" and "not
-- looked at yet" were the same state.
--
-- this is the smallest thing that separates them. a payee may name the adapter
-- that buys for it, null meaning nobody has written one. the worklist function
-- then answers the question the registry could not: which vendors do we have
-- prices for and no way to pay.
-- ============================================================================

alter table public.payees
  add column if not exists adapter_slug text;

alter table public.payees
  drop constraint if exists payees_adapter_slug_format;

alter table public.payees
  add constraint payees_adapter_slug_format
  check (adapter_slug is null or adapter_slug ~ '^[a-z][a-z0-9-]{1,39}$');

comment on column public.payees.adapter_slug is
  'the worker adapter that can buy at this payee. null means nothing can buy here yet, which is a worklist item rather than a mistake.';

create or replace view public.v_payee_adapters
with (security_invoker = false) as
select p.slug            as payee_slug,
       p.display_name,
       p.payee_kind,
       p.adapter_slug,
       (p.adapter_slug is not null) as has_adapter,
       (select count(*) from public.payee_offers o where o.payee_slug = p.slug) as offer_count
  from public.payees p;

grant select on public.v_payee_adapters to anon, authenticated, service_role;

-- the worklist: a vendor we have priced but cannot pay. priced first, because a
-- vendor with twenty offers is worth an adapter more than one with a single row.
create or replace function public.payees_without_adapter()
returns table (
  payee_slug   text,
  display_name text,
  payee_kind   public.chipin_payee_kind,
  offer_count  bigint
)
language sql
stable
security definer
set search_path = ''
as $$
  select p.slug, p.display_name, p.payee_kind, count(o.id)
    from public.payees p
    join public.payee_offers o on o.payee_slug = p.slug
   where p.adapter_slug is null
   group by p.slug, p.display_name, p.payee_kind
   order by count(o.id) desc, p.slug;
$$;

revoke all on function public.payees_without_adapter() from public;
grant execute on function public.payees_without_adapter() to anon, authenticated, service_role;
