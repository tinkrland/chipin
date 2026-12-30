-- ============================================================================
-- 3600. the shelf is the eight buckets a builder shops in
-- ----------------------------------------------------------------------------
-- 0042 replaced the guessed groups with the owner's list. what is tested here
-- is that the list is the list, that it is in the order it was given, that a
-- category cannot fall off it, and that a bucket with nothing under it shows up
-- instead of vanishing.
-- ============================================================================
do $$
declare
  v_groups    text[];
  v_infra     text[];
  v_data      text[];
  v_edge      text[];
  v_mapped    integer;
  v_enum      integer;
  v_row       public.v_bucket_taxonomy;
begin
  -- ---------------------------------------- the eight, in the given order ---
  select array_agg(slug order by position) into v_groups
    from chipin.bucket_groups
   where slug <> 'other';

  if v_groups <> array['burst-ai-compute', 'persistent-nodes', 'data-and-state',
                      'saas-dev-seats', 'edge-network', 'perms-licensure',
                      'lab-hardware', 'buffer-fees'] then
    raise exception 'unexpected buckets: %', v_groups;
  end if;

  -- the fallback sorts after the eight rather than among them
  select array_agg(slug order by position) into v_groups
    from chipin.bucket_groups
   where slug = 'other';
  if v_groups <> array['other'] then
    raise exception 'the fallback must sort last, got %', v_groups;
  end if;

  -- ------------------------------------- compute and credits share a shelf ---
  select array_agg(s.label order by s.position) into v_infra
    from chipin.bucket_subgroups s
   where s.group_slug = 'burst-ai-compute';
  if v_infra <> array['compute', 'api credits'] then
    raise exception 'a training run and a credit pack are the same shelf, got %', v_infra;
  end if;

  select array_agg(s.label order by s.position) into v_data
    from chipin.bucket_subgroups s
   where s.group_slug = 'data-and-state';
  if v_data <> array['database', 'object storage'] then
    raise exception 'unexpected data and state subheadings: %', v_data;
  end if;

  -- ---------------------------------- a domain is not a block of its own ---
  select array_agg(s.label order by s.position) into v_edge
    from chipin.bucket_subgroups s
   where s.group_slug = 'edge-network';
  if v_edge <> array['domain', 'dns', 'networking'] then
    raise exception 'unexpected edge and network subheadings: %', v_edge;
  end if;

  if exists (select 1 from chipin.bucket_groups where slug = 'domain'
                                                 or slug = 'renewable') then
    raise exception 'a domain must not be a bucket, it belongs under edge and network';
  end if;

  -- --------------------------------------- nothing falls off the shelf ---
  select count(*) into v_mapped from chipin.bucket_subgroups;
  select count(*) into v_enum
    from pg_enum e
    join pg_type t on t.oid = e.enumtypid
   where t.typname = 'chipin_preset_category';
  if v_mapped <> v_enum then
    raise exception 'every category needs a subheading: % values, % mapped', v_enum, v_mapped;
  end if;

  -- ---------------------------------- a bucket with nothing under it shows ---
  select * into v_row
    from public.v_bucket_taxonomy
   where group_slug = 'buffer-fees';
  if v_row.group_label is distinct from 'buffer & fees' then
    raise exception 'buffer and fees must be on the shelf, got %', v_row.group_label;
  end if;
  if v_row.category is not null or coalesce(v_row.shape_count, -1) <> 0 then
    raise exception 'buffer and fees has no subheading yet, got % %', v_row.category, v_row.shape_count;
  end if;
  if v_row.unit_hint is distinct from 'reserve block, percent' then
    raise exception 'the unit framing is the owner wording, got %', v_row.unit_hint;
  end if;

  -- ------------------------------------------ filing and populating ---
  insert into chipin.bucket_templates
    (slug, category, name, unit_label, unit_scale, gift_kind, binding_scope, notes)
  values ('managed_postgres', 'database', 'managed postgres', 'month', 1,
          'infrastructure', 'provider', 'created before it is populated');

  select * into v_row from public.v_bucket_taxonomy where category = 'database';
  if v_row.shape_count <> 1 then
    raise exception 'a filed shape must count, got %', v_row.shape_count;
  end if;
  if v_row.populated_count <> 0 then
    raise exception 'a shape with no vendor must read as unpopulated, got %', v_row.populated_count;
  end if;

  insert into public.payee_offers
    (payee_slug, resource_key, unit_label, unit_scale, unit_price_minor,
     fee_bps, fee_min_minor, tax_bps, source_url)
  values ('gmicloud', 'managed_postgres', 'month', 1, 1900, 0, 0, 0,
          'https://example.com/gmicloud-postgres');

  select * into v_row from public.v_bucket_taxonomy where category = 'database';
  if v_row.populated_count <> 1 then
    raise exception 'an offer must populate the bucket, got %', v_row.populated_count;
  end if;

  raise notice 'bucket taxonomy: all assertions passed';
end $$;
