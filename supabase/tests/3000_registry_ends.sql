-- ============================================================================
-- 3000: a registry chipin ends, a project chipin does not
-- ----------------------------------------------------------------------------
-- the two surfaces are separated by time and nothing else, so what is asserted
-- here is that the split is structural: you cannot store a project chipin with
-- an end date or a registry without one, you cannot publish a registry that has
-- already ended, and the worker ends the right ones and only the right ones.
-- ============================================================================
do $$
declare
  v_builder uuid := tests.id('builder');
  v_cur     text;
  v_proj    uuid;
  v_ended   uuid;
  v_future  uuid;
  v_build   uuid;
  v_item    uuid;
  v_row     record;
  v_n       integer;
  v_err     text;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  select currency into v_cur from public.projects where id = tests.id('project');

  -- ------------------------------------------- the split is in the schema ---
  -- a project chipin has no end date
  begin
    update public.projects set ends_at = current_date + 10 where id = tests.id('project');
    raise exception 'expected a project chipin to refuse an end date';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%projects_registry_ends%' or v_err like '%check constraint%',
    format('unexpected error: %s', v_err);

  -- a registry chipin must carry one
  begin
    insert into public.projects (owner_id, slug, title, status, published_at, kind, beneficiary_kind, beneficiary_name)
    values (v_builder, 'undated-shower', 'A shower with no date', 'draft', null, 'event', 'child', 'Ada');
    raise exception 'expected an undated registry to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%projects_registry_ends%' or v_err like '%check constraint%',
    format('unexpected error: %s', v_err);

  -- ------------------------------------------ a live registry ends in future ---
  begin
    insert into public.projects (owner_id, slug, title, status, published_at, kind, beneficiary_kind, beneficiary_name, ends_at)
    values (v_builder, 'past-shower', 'A shower that already happened', 'live', now(),
            'event', 'child', 'Ada', current_date - 1);
    raise exception 'expected a live registry ending in the past to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%has ended%', format('unexpected error: %s', v_err);

  -- a draft may hold a past date, because it is not live yet
  insert into public.projects (owner_id, slug, title, status, published_at, kind, beneficiary_kind, beneficiary_name, ends_at)
  values (v_builder, 'draft-shower', 'Not published yet', 'draft', null, 'event', 'child', 'Ada', current_date - 1)
  returning id into v_proj;
  assert v_proj is not null, 'a draft registry should be allowed to carry a past date';

  -- and publishing it is then refused, which is the point of the guard
  begin
    update public.projects set status = 'live', published_at = now() where id = v_proj;
    raise exception 'expected publishing an ended registry to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  assert v_err like '%has ended%', format('unexpected error: %s', v_err);
  delete from public.projects where id = v_proj;

  -- -------------------------------------------------- three chipins to sort ---
  -- the state the clock produces: published for a future date, now in the past.
  -- constructing it needs the trigger off, because the guard exists to stop a
  -- person doing this, not to stop time. the check constraint still applies.
  set local session_replication_role = replica;
  insert into public.projects (owner_id, slug, title, status, published_at, kind, beneficiary_kind, beneficiary_name, ends_at)
  values (v_builder, 'shower-ended', 'Ended shower', 'live', now(), 'event', 'child', 'Ada', current_date - 2)
  returning id into v_ended;
  set local session_replication_role = origin;

  insert into public.projects (owner_id, slug, title, status, published_at, kind, beneficiary_kind, beneficiary_name, ends_at)
  values (v_builder, 'shower-future', 'Future shower', 'live', now(), 'event', 'child', 'Ada', current_date + 5)
  returning id into v_future;

  insert into public.projects (owner_id, slug, title, status, published_at, kind)
  values (v_builder, 'ongoing-build', 'An ongoing build', 'live', now(), 'project')
  returning id into v_build;

  -- one gift bucket each, so every chipin has something that could close
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled, gift_kind)
  values (v_ended, 1, 'a stroller', 'stroller', 1, 24000, 2, 'object')
  returning id into v_item;
  assert v_item is not null, 'the ended registry needs a bucket';

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled, gift_kind)
  values (v_future, 1, 'a high chair', 'chair', 1, 12000, 3, 'object');

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled, gift_kind, resource_key)
  values (v_build, 1, 'ten h100 hours', 'hour', 1, 260, 10, 'compute', 'h100');

  -- ------------------------------------------------------- the worker runs ---
  select public.close_due_registries(50) into v_n;
  assert v_n = 1, format('expected exactly one bucket closed, got %s', v_n);

  select i.* into v_row from public.resource_items i
  where i.project_id = v_ended order by i.position limit 1;
  assert v_row.status = 'closed', format('the ended registry should be closed, is %s', v_row.status);
  assert v_row.close_reason = 'registry ended ' || (current_date - 2)::text,
    format('the reason should name the date, got %s', v_row.close_reason);

  -- the future registry and the project chipin are untouched
  assert (select count(*) from public.resource_items
          where project_id = v_future and status = 'open') = 1,
    'a registry that has not ended must keep taking money';
  assert (select count(*) from public.resource_items
          where project_id = v_build and status = 'open') = 1,
    'a project chipin has no end date and must never be closed by the clock';

  -- running again closes nothing, because there is nothing left open
  select public.close_due_registries(50) into v_n;
  assert v_n = 0, format('closing is idempotent, expected 0, got %s', v_n);

  -- a closed registry bucket refuses money like any other closed bucket
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', tests.id('stranger')::text, true);
  begin
    perform public.start_contribution(
      (select id from public.resource_items where project_id = v_ended limit 1),
      1, 'key-registry-ended');
    raise exception 'expected an ended registry to refuse a contribution';
  exception when others then
    v_err := sqlerrm;
  end;
  assert v_err like '%not accepting contributions%', format('unexpected error: %s', v_err);

  -- ------------------------------------------------------ the shelf can tell ---
  select * into v_row from public.v_registry where slug = 'shower-future';
  assert v_row.kind = 'event', format('expected an event registry, got %s', v_row.kind);
  assert v_row.days_left = 5, format('expected 5 days left, got %s', v_row.days_left);
  assert v_row.is_due = false, 'a future registry is not due';

  select * into v_row from public.v_registry where slug = 'shower-ended';
  assert v_row.days_left = -2, format('expected -2 days left, got %s', v_row.days_left);
  assert v_row.is_due = true, 'an ended registry is due';

  select * into v_row from public.v_registry where slug = 'ongoing-build';
  assert v_row.kind = 'project', format('expected a project chipin, got %s', v_row.kind);
  assert v_row.ends_at is null, 'a project chipin has no end date to show';
  assert v_row.days_left is null, 'and therefore no days left';

  -- --------------------------------------------------- only the worker may ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  begin
    perform public.close_due_registries(50);
    raise exception 'expected a signed-in owner to be refused';
  exception when insufficient_privilege then
    null;
  end;

  -- --------------------------------------------------------- the ledger holds ---
  if (select coalesce(sum(balance_minor), 0) from chipin.v_account_balances) <> 0 then
    raise exception 'closing a registry must move no money, ledger sums to %',
      (select sum(balance_minor) from chipin.v_account_balances);
  end if;

  perform set_config('request.jwt.claim.role', 'service_role', true);
  raise notice 'registry ends: all assertions passed';
end $$;

\echo 'registry ends: all assertions passed'
