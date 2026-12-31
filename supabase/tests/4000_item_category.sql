-- ============================================================================
-- 3900. an item says what kind of thing it is, or is on the worklist
-- ============================================================================
do $$
declare
  v_proj   uuid := tests.id('project');
  v_preset uuid;
  v_item   uuid;
  v_plain  uuid;
  v_cat    public.chipin_preset_category;
  v_err    text;
  v_con    text;
begin
  select id into v_preset from public.provider_presets where slug = 'runpod-h100-hour';
  if v_preset is null then raise exception 'the suite needs the runpod preset'; end if;

  -- backfill: an item that already points at a source of truth is told its
  -- category, so no item is left unknown when it could have been known
  if exists (
    select 1 from public.resource_items i
      join public.provider_presets p on p.id = i.provider_preset_id
     where i.category is distinct from p.category
  ) then
    raise exception 'an item with a provider preset must carry that preset category';
  end if;

  -- an item from a preset is told, without being asked
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, provider_preset_id)
  values (v_proj, 1041, 'gpu hour', 'hour', 1, 200, 10, 'compute', v_preset)
  returning id, category into v_item, v_cat;

  if v_cat is distinct from 'compute' then
    raise exception 'a preset item must take the preset category, got %', v_cat;
  end if;

  -- a declaration that contradicts its source is refused
  begin
    insert into public.resource_items
      (project_id, position, title, unit_label, unit_scale, unit_price_minor,
       qty_target_scaled, gift_kind, provider_preset_id, category)
    values (v_proj, 1042, 'gpu hour', 'hour', 1, 200, 10, 'compute', v_preset, 'api');
    raise exception 'expected a category contradicting the preset to be refused';
  exception when sqlstate '23514' then
    get stacked diagnostics v_con = constraint_name;
    v_err := sqlerrm;
  end;
  if v_con is distinct from 'resource_items_category_agrees' then
    raise exception 'expected the category guard, got %: %', coalesce(v_con, 'nothing'), coalesce(v_err, '');
  end if;

  -- a plain item may say nothing, and that is a worklist item rather than a
  -- failure. this is the population the claim rule will have to handle.
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 1043, 'unknown thing', 'unit', 1, 100, 5, 'object', 'thing')
  returning id into v_plain;

  if (select category from public.resource_items where id = v_plain) is not null then
    raise exception 'a plain item with no category must stay null';
  end if;
  if not exists (select 1 from public.items_missing_category() w where w.item_id = v_plain) then
    raise exception 'an item that cannot say what it is must reach the worklist';
  end if;

  -- and saying it takes the item off the worklist
  update public.resource_items set category = 'compute' where id = v_plain;
  if exists (select 1 from public.items_missing_category() w where w.item_id = v_plain) then
    raise exception 'an item that says what it is must leave the worklist';
  end if;

  raise notice 'item category: all assertions passed';
end $$;
