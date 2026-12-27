-- ============================================================================
-- chipin.build :: 0036 :: the bucket catalogue, created before it is populated
-- ----------------------------------------------------------------------------
-- owner's steer, 2026-12-27: buckets get created first, populated later. so the
-- catalogue is a table, not something inferred from price rows. a bucket exists
-- as a shape before any vendor sells it, and populating it means inserting
-- offers against its slug, nothing else.
--
-- this is the layer that was missing. provider_presets names a provider and
-- carries a suggested price, so it is a priced thing rather than a bucket. a
-- category bucket is the opposite: it has no vendor and no price, and it is
-- exactly what several vendors can deliver.
--
-- only two categories can be vendor-neutral, and 0025 already said so: a compute
-- hour and a dollar of api credits are the same thing at different vendors, while
-- a neon month, a registrar renewal and a 529 each belong to one vendor or rail.
-- so the catalogue seeds two shapes rather than seven. the rest arrive as
-- provider-bound templates when an adapter is populated, which is the point of
-- doing this first.
-- ============================================================================

create table if not exists chipin.bucket_templates (
  slug          text primary key,
  category      public.chipin_preset_category not null,
  name          text not null,
  unit_label    text not null,
  unit_scale    integer not null,
  gift_kind     public.chipin_gift_kind not null,
  binding_scope public.chipin_purchase_binding not null,
  notes         text,
  is_active     boolean not null default true,
  created_at    timestamptz not null default now(),

  constraint bucket_templates_slug_format check (slug ~ '^[a-z0-9][a-z0-9_]{1,59}$'),
  constraint bucket_templates_name_len check (char_length(btrim(name)) between 1 and 120),
  constraint bucket_templates_label_len check (char_length(btrim(unit_label)) between 1 and 60),
  constraint bucket_templates_scale_valid check (unit_scale in (1, 10, 100, 1000, 10000)),

  -- the same rule as items, because the template is what an item copies: a
  -- category bucket is money-denominated, so the quantity IS the currency and
  -- the unit label cannot lie about it.
  constraint bucket_templates_category_is_money
    check (binding_scope <> 'category' or unit_scale = 100),

  -- and the same narrowing 0025 applied, so a template cannot promise a
  -- vendor-neutral subscription month that no vendor can honour
  constraint bucket_templates_category_gift
    check (binding_scope <> 'category' or gift_kind in ('api_credits', 'compute'))
);

comment on table chipin.bucket_templates is
  'the shape of a fundable bucket, before any vendor sells it. populated later by payee_offers sharing the slug as resource_key.';
comment on column chipin.bucket_templates.slug is
  'doubles as the resource_key that payee_offers uses, so the catalogue and the price book share one vocabulary.';

-- ---------------------------------------------------------------- the seed ---
-- two shapes, because two categories are genuinely vendor-neutral. no price and
-- no vendor: that is the state this migration exists to create.
insert into chipin.bucket_templates (slug, category, name, unit_label, unit_scale, gift_kind, binding_scope, notes)
values
  ('compute', 'compute', 'compute', 'USD of compute', 100, 'compute', 'category',
   'one unit is one dollar of compute, because the same hour costs different amounts at different vendors'),
  ('api_credits', 'api', 'api credits', 'USD of credit', 100, 'api_credits', 'category',
   'one unit is one dollar of credit at whichever lab the backer picked')
on conflict (slug) do nothing;

-- ------------------------------------------------- the item may name one -----
alter table public.resource_items
  add column if not exists template_slug text
    references chipin.bucket_templates (slug) on delete restrict;

comment on column public.resource_items.template_slug is
  'the catalogue shape this bucket was listed from. optional, but when set the shape is authoritative.';

-- a template is a shape, not a sticker. an item that names one has to be that
-- shape, or the catalogue is decoration.
create or replace function chipin.guard_item_template()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_t chipin.bucket_templates;
begin
  if new.template_slug is null then
    return new;
  end if;

  select * into v_t from chipin.bucket_templates where slug = new.template_slug;

  if not v_t.is_active then
    raise exception 'bucket template % is no longer active', new.template_slug
      using errcode = '23514';
  end if;

  if new.resource_key is distinct from v_t.slug then
    raise exception 'a bucket listed from % must use that slug as its resource_key (got %)',
      v_t.slug, coalesce(new.resource_key, 'nothing') using errcode = '23514';
  end if;

  if new.unit_scale <> v_t.unit_scale then
    raise exception 'template % is scaled % and this bucket is scaled %', v_t.slug, v_t.unit_scale, new.unit_scale
      using errcode = '23514';
  end if;

  if new.unit_label <> v_t.unit_label then
    raise exception 'template % is labelled "%" and this bucket says "%"', v_t.slug, v_t.unit_label, new.unit_label
      using errcode = '23514';
  end if;

  if new.gift_kind <> v_t.gift_kind then
    raise exception 'template % is a % bucket and this one is %', v_t.slug, v_t.gift_kind, new.gift_kind
      using errcode = '23514';
  end if;

  if new.binding_scope <> v_t.binding_scope then
    raise exception 'template % binds by % and this bucket binds by %', v_t.slug, v_t.binding_scope, new.binding_scope
      using errcode = '23514';
  end if;

  return new;
end;
$$;

-- named to sort after resource_items_purpose_kind, which derives gift_kind.
-- same-timing triggers fire in name order and this one reads gift_kind.
drop trigger if exists resource_items_template_shape on public.resource_items;
create trigger resource_items_template_shape
  before insert or update of template_slug, resource_key, unit_label, unit_scale, gift_kind, binding_scope
  on public.resource_items
  for each row execute function chipin.guard_item_template();

-- ------------------------------------------------------------- the catalogue -
-- created first, populated later is only useful if you can see which is which.
create or replace view public.v_bucket_catalogue
with (security_invoker = false) as
select
  t.slug,
  t.category,
  t.name,
  t.unit_label,
  t.unit_scale,
  t.gift_kind,
  t.binding_scope,
  count(distinct o.payee_slug) as payee_count,
  count(distinct o.payee_slug) > 0 as is_populated,
  -- the charge already carries the registry and privacy flat fees (0030), so the
  -- reserve is that charge plus the tax allowance. one unit is unit_scale scaled.
  min(chipin.offer_reserve_minor(o.unit_charge_minor, o.unit_scale, o.fee_bps,
                                 o.fee_min_minor, o.tax_bps, o.unit_scale))
    filter (where o.id is not null) as cheapest_reserve_minor,
  max(o.captured_at) as priced_at
from chipin.bucket_templates t
left join public.payee_offers o on o.resource_key = t.slug
where t.is_active
group by t.slug, t.category, t.name, t.unit_label, t.unit_scale, t.gift_kind, t.binding_scope;

comment on view public.v_bucket_catalogue is
  'every bucket shape, and whether any vendor sells it yet. a row with no payees is a bucket created first and not yet populated.';

grant select on public.v_bucket_catalogue to anon, authenticated, service_role;

revoke all on function chipin.guard_item_template() from public;
