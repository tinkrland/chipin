-- ============================================================================
-- 3600. the shelf is two levels, and nothing falls off it
-- ----------------------------------------------------------------------------
-- the flat category enum let a bucket be filed under a heading that was also a
-- kind of thing, so "domain" had to be its own block. it is a renewable now.
-- ============================================================================
do $$
declare
  v_enum_count   integer;
  v_mapped_count integer;
  v_labels       text[];
  v_shapes       integer;
  v_populated    integer;
begin
  -- ------------------------------- every category has somewhere to live -----
  select count(*) into v_enum_count
    from pg_enum e
    join pg_type t on t.oid = e.enumtypid
   where t.typname = 'chipin_preset_category';

  select count(*) into v_mapped_count from chipin.bucket_subgroups;

  if v_enum_count <> v_mapped_count then
    raise exception 'every category needs a subgroup: % values, % mapped',
      v_enum_count, v_mapped_count;
  end if;

  -- ------------------------------- infrastructure, in the order given ------
  select array_agg(s.label order by s.position) into v_labels
    from chipin.bucket_subgroups s
   where s.group_slug = 'infrastructure';

  if v_labels <> array['compute', 'database', 'object storage', 'networking', 'dns'] then
    raise exception 'unexpected infrastructure subheadings: %', v_labels;
  end if;

  -- ------------------------------- a domain is a renewable, not a block ----
  if (select group_slug from chipin.bucket_subgroups where category = 'domain') <> 'renewable' then
    raise exception 'a domain must sit under renewable';
  end if;

  if exists (select 1 from chipin.bucket_groups where slug = 'domain') then
    raise exception 'domain must not be a group of its own';
  end if;

  -- ------------------------------- the tree reads top down -----------------
  if (select group_label from public.v_bucket_taxonomy order by group_position limit 1)
     <> 'infrastructure' then
    raise exception 'infrastructure must be the first group';
  end if;

  -- ------------------------------- counts follow the shapes ---------------
  select shape_count, populated_count into v_shapes, v_populated
    from public.v_bucket_taxonomy
   where category = 'database';

  if v_shapes <> 0 or v_populated <> 0 then
    raise exception 'database should start empty, got % shapes and % populated', v_shapes, v_populated;
  end if;

  insert into chipin.bucket_templates
    (slug, category, name, unit_label, unit_scale, gift_kind, binding_scope)
  values ('postgres_month', 'database', 'a month of postgres', 'month', 1, 'infrastructure', 'provider');

  select shape_count, populated_count into v_shapes, v_populated
    from public.v_bucket_taxonomy
   where category = 'database';

  if v_shapes <> 1 then
    raise exception 'a shape must show under its subgroup, got %', v_shapes;
  end if;
  if v_populated <> 0 then
    raise exception 'a shape with no vendor must read as unpopulated, got %', v_populated;
  end if;

  insert into public.payee_offers
    (payee_slug, resource_key, unit_label, unit_scale, unit_price_minor, fee_bps, fee_min_minor, tax_bps)
  select p.slug, 'postgres_month', 'month', 1, 1500, 0, 0, 0
    from public.payees p
   where p.payee_kind = 'cloud'
   limit 1;

  select populated_count into v_populated
    from public.v_bucket_taxonomy
   where category = 'database';

  if v_populated <> 1 then
    raise exception 'an offer must populate the shape, got %', v_populated;
  end if;

  raise notice 'bucket taxonomy: all assertions passed';
end $$;
