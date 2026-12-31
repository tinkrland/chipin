-- ============================================================================
-- 0047. an item says what kind of thing it is
-- ----------------------------------------------------------------------------
-- 0046 let an adapter declare the categories it can buy and then could not use
-- it: two of sixty six items carry a template slug, so an item mostly does not
-- say what it is and a claim rule on its category would refuse everything.
-- this is the missing half. an item may record its category, and when it comes
-- from a provider preset or a bucket template that already knows, the item is
-- told rather than asked. a declaration that disagrees with its source is
-- refused, so the two can never drift apart.
-- ============================================================================

alter table public.resource_items
  add column if not exists category public.chipin_preset_category;

comment on column public.resource_items.category is
  'what kind of thing this bucket buys. null means the item has not said, which is a worklist item rather than a mistake.';

update public.resource_items i
   set category = p.category
  from public.provider_presets p
 where p.id = i.provider_preset_id
   and p.category is not null
   and i.category is null;

update public.resource_items i
   set category = t.category
  from chipin.bucket_templates t
 where t.slug = i.template_slug
   and i.category is null;

create or replace function chipin.fill_item_category()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_preset public.chipin_preset_category;
  v_tpl    public.chipin_preset_category;
  v_known  public.chipin_preset_category;
begin
  if new.provider_preset_id is not null then
    select p.category into v_preset from public.provider_presets p where p.id = new.provider_preset_id;
  end if;

  if new.template_slug is not null then
    select t.category into v_tpl from chipin.bucket_templates t where t.slug = new.template_slug;
  end if;

  if v_preset is not null and v_tpl is not null and v_preset <> v_tpl then
    raise exception 'the preset says % and the template says %, the item cannot be both', v_preset, v_tpl
      using errcode = '23514', constraint = 'resource_items_category_agrees';
  end if;

  v_known := coalesce(v_preset, v_tpl);

  if v_known is not null then
    if new.category is not null and new.category <> v_known then
      raise exception 'this item is % from its %, not %', v_known,
        case when v_preset is not null then 'provider preset' else 'bucket template' end,
        new.category
        using errcode = '23514', constraint = 'resource_items_category_agrees';
    end if;
    new.category := v_known;
  end if;

  return new;
end $$;

create trigger resource_items_fill_category
  before insert or update of category, provider_preset_id, template_slug on public.resource_items
  for each row execute function chipin.fill_item_category();

-- the worklist: a bucket that cannot say what it is blocks any claim rule that
-- needs to know. rls still applies, because this is a read of user items.
create or replace function public.items_missing_category()
returns table (item_id uuid, project_id uuid, title text, gift_kind public.chipin_gift_kind)
language sql
stable
security invoker
set search_path = ''
as $$
  select i.id, i.project_id, i.title, i.gift_kind
    from public.resource_items i
   where i.category is null
   order by i.created_at;
$$;

grant execute on function public.items_missing_category() to anon, authenticated, service_role;
