-- ============================================================================
-- 1800 :: the contribution entry points
-- ----------------------------------------------------------------------------
-- What 0023 promises: an anonymous caller has no door at all, a signed-in
-- caller still has one, and the gateway's entry point can only be reached by
-- the service role.
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_gpu    uuid := tests.id('item_gpu');
  v_probe  uuid;
  v_builder uuid := '11111111-1111-1111-1111-111111111111';
  v_stranger uuid := '22222222-2222-2222-2222-222222222222';
  v_c      public.contributions;
  v_c2     public.contributions;
  v_err    text;
  v_n      integer;
begin
  -- This suite is about entry points, not capacity. It lifts the open-quote cap
  -- and works on its own item, so whatever earlier suites left behind cannot
  -- decide the result.
  update chipin.settings set max_open_quotes_per_item = 50, max_quotes_per_hour = 500;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled
  )
  select project_id, 91, 'entry point probe', unit_label, unit_scale, unit_price_minor,
         unit_scale * 100000
  from public.resource_items
  where id = v_gpu
  returning id into v_probe;

  -- ---------------------------------------- 1. anon has no door at all ------
  -- The message matters: a permission denial proves the grant is gone, while
  -- the gateway message would mean only the body is standing in the way. If a
  -- later migration re-grants execute, this assertion is what notices.
  execute 'set role anon';
  begin
    perform public.start_contribution(v_probe, 1000, 'key-anon-0001', null, false, 'anon@example.com');
    execute 'reset role';
    raise exception 'anon must not be able to execute start_contribution';
  exception when insufficient_privilege then
    v_err := sqlerrm;
    execute 'reset role';
  end;
  assert v_err like '%permission denied for function start_contribution%',
    format('the grant must be gone, not just the actor: %s', v_err);

  execute 'set role anon';
  begin
    perform public.start_contribution_for(null, v_probe, 1000, 'key-anon-0002', null, false, 'anon@example.com');
    execute 'reset role';
    raise exception 'anon must not be able to execute start_contribution_for';
  exception when insufficient_privilege then
    v_err := sqlerrm;
    execute 'reset role';
  end;
  assert v_err like '%permission denied for function start_contribution_for%',
    format('the gateway entry point must be closed to anon: %s', v_err);

  -- nothing was written by either attempt
  assert not exists (
    select 1 from public.contributions
    where idempotency_key in ('key-anon-0001', 'key-anon-0002')
  ), 'a refused caller must leave no row behind';

  -- ------------------------------- 2. authenticated cannot pose as the edge --
  execute 'set role authenticated';
  begin
    perform public.start_contribution_for(v_builder, v_probe, 1000, 'key-auth-0003');
    execute 'reset role';
    raise exception 'a signed-in caller must not be able to supply its own actor';
  exception when insufficient_privilege then
    execute 'reset role';
  end;

  -- -------------------- 3. the signed-in door still refuses a null actor ----
  -- The grant is not the only thing standing here: even with execute restored,
  -- an actor-less call has to come through the gateway.
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', '', true);

  begin
    perform public.start_contribution(v_probe, 1000, 'key-null-0004');
    raise exception 'expected an actor-less call to be refused';
  exception when sqlstate '42501' then v_err := sqlerrm;
  end;
  assert v_err like '%must go through the contribution gateway%', format('unexpected error: %s', v_err);

  -- ------------------------------------------ 4. a real actor is recorded ---
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  v_c := public.start_contribution(v_probe, 1000, 'key-auth-0005');
  assert v_c.contributor_id = v_stranger, 'the JWT subject is the contributor';
  assert v_c.contributor_scope = v_stranger::text;

  -- ------------------------------- 5. the gateway's actor is the one passed --
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', '', true);

  v_c2 := public.start_contribution_for(v_builder, v_probe, 1000, 'key-gw-0006');
  assert v_c2.contributor_id = v_builder, 'the gateway actor lands on the row';
  assert v_c2.contributor_scope = v_builder::text;

  -- a guest arriving through the gateway keeps a null actor and an email
  v_c2 := public.start_contribution_for(null, v_probe, 1000, 'key-gw-0007', null, false, 'Gw@Example.com');
  assert v_c2.contributor_id is null;
  assert v_c2.contributor_email = 'gw@example.com';
  assert v_c2.contributor_scope = 'gw@example.com';

  -- ----------------------------- 6. a bogus actor is a bug, not a guest -----
  begin
    perform public.start_contribution_for(
      '99999999-9999-9999-9999-999999999999', v_probe, 1000, 'key-gw-0008');
    raise exception 'expected an unknown actor to be refused';
  exception when sqlstate '42501' then v_err := sqlerrm;
  end;
  assert v_err like '%create a profile%', format('unexpected error: %s', v_err);

  -- ------------------------------- 7. a guest with no email cannot be scoped --
  begin
    perform public.start_contribution_for(null, v_probe, 1000, 'key-gw-0009');
    raise exception 'expected an unscoped guest to be refused';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%email is required%', format('unexpected error: %s', v_err);

  -- ------------------- 8. idempotency is scoped to the actor, not the key ---
  -- Two different people reusing one key must not collide, or one backer's
  -- retry would hand back another backer's row.
  perform set_config('request.jwt.claim.role', 'service_role', true);
  v_c := public.start_contribution_for(v_builder, v_probe, 1000, 'key-shared-0010');
  v_c2 := public.start_contribution_for(v_stranger, v_probe, 1000, 'key-shared-0010');
  assert v_c.id <> v_c2.id, 'the same key under two actors is two rows';

  select count(*) into v_n from public.contributions where idempotency_key = 'key-shared-0010';
  assert v_n = 2, format('expected 2 rows for a shared key, got %s', v_n);

  -- and a replay for the same actor is the same row
  v_c2 := public.start_contribution_for(v_builder, v_probe, 1000, 'key-shared-0010');
  assert v_c2.id = v_c.id, 'a replay under the same actor is the same row';

  update chipin.settings set max_open_quotes_per_item = 2, max_quotes_per_hour = 60;

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);

  raise notice 'contribution entry points: all assertions passed';
end $$;
