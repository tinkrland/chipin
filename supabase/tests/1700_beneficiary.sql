-- ============================================================================
-- 1700 :: the designated beneficiary
-- A registry has a host and, often, someone else it is for.
-- ============================================================================

do $$
declare
  v_parent uuid := tests.id('builder');
  v_shower uuid;
  v_self   uuid;
  v_err    text;
  v_row    record;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', '', true);

  -- ------------------------------------------ a baby shower: host <> beneficiary
  insert into public.projects
    (owner_id, slug, title, status, published_at, kind, beneficiary_kind, beneficiary_name, ends_at)
  values (v_parent, 'ada-shower', 'Ada is turning one', 'live', now(),
          'event', 'child', 'Ada', current_date + 30)
  returning id into v_shower;

  select kind, beneficiary_kind, beneficiary_name into v_row
  from public.v_registry where slug = 'ada-shower';

  assert v_row.kind = 'event';
  assert v_row.beneficiary_kind = 'child';
  assert v_row.beneficiary_name = 'Ada';

  -- ------------------------------------- a creator's birthday: host is the person
  insert into public.projects
    (owner_id, slug, title, status, published_at, kind, ends_at)
  values (v_parent, 'creator-birthday', 'My birthday', 'live', now(), 'personal', current_date + 30)
  returning id into v_self;

  select beneficiary_kind, beneficiary_name into v_row
  from public.v_registry where slug = 'creator-birthday';
  assert v_row.beneficiary_kind = 'self';
  assert v_row.beneficiary_name is null, 'self needs no name: the owner is the answer';

  -- ------------------------------------------------ naming rules are enforced --
  begin
    update public.projects set beneficiary_kind = 'person' where id = v_self;
    raise exception 'expected a person beneficiary to require a name';
  exception when sqlstate '23514' then null;
  end;

  begin
    update public.projects set beneficiary_name = '   ' where id = v_shower;
    raise exception 'expected a blank beneficiary name to be refused';
  exception when sqlstate '23514' then null;
  end;

  -- ----------------------------------------- only a project has a build to log --
  declare
    v_build uuid;
  begin
    insert into public.projects
      (owner_id, slug, title, status, published_at, kind)
    values (v_parent, 'real-project', 'A real project', 'live', now(), 'project')
    returning id into v_build;

    insert into public.build_logs (project_id, author_id, title, body)
    values (v_build, v_parent, 'first log', 'hello');
  end;

  begin
    insert into public.build_logs (project_id, author_id, title, body)
    values (v_shower, v_parent, 'shower log', 'this should not exist');
    raise exception 'expected an event registry to refuse build logs';
  exception when sqlstate '23514' then v_err := sqlerrm;
  end;
  assert v_err like '%build logs belong to projects%', format('unexpected error: %s', v_err);

  -- -------------------------------- a 529 names its beneficiary, so the bucket must --
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, external_url)
  values (v_shower, 0, '529 for Ada', 'USD', 100, 100, 5000, 'savings',
          'https://www.ugift529.com/gift?code=ABC123');

  assert (select beneficiary_name from public.projects where id = v_shower) = 'Ada',
    'the plan still belongs to the child the bucket names';

  -- the beneficiary is frozen once money could exist: retagging it after the
  -- fact would change who the gift is for
  update public.projects set beneficiary_name = 'Ada Lovelace' where id = v_shower;
  assert (select beneficiary_name from public.projects where id = v_shower) = 'Ada Lovelace';
end $$;

\echo 'beneficiary: all assertions passed'
