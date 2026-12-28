-- ============================================================================
-- 3300 the ask can move, and the verdict follows it
-- ----------------------------------------------------------------------------
-- the owner's case: "even if your target hit, you can realize with gpu etc. you
-- need more hours to train". so the first assertions are that raising the ask on
-- a bucket that already reached it makes it payable again, which it did not
-- before this migration.
--
-- the rest is the same amendment pattern one level up, with the one rule that
-- matters: a registry the clock has already ended cannot be given a new date.
-- ============================================================================
do $$
declare
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');
  v_proj     uuid := tests.id('project');
  v_reg      uuid;
  v_item     uuid;
  v_c        public.contributions;
  v_pay      record;
  v_row      public.resource_items;
  v_prec     record;
  v_err      text;
  v_n        integer;
  v_events   integer;
begin
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  -- ------------------------------------- a bucket that hit its target ---
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 971, 'ten hours of h100', 'hour', 1, 260, 10, 'compute', 'h100')
  returning id into v_item;

  perform public.set_item_payees(v_item, array['gmicloud']);

  v_c := public.start_contribution(v_item, 10, 'key-more-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_more_1', v_c.id, 'pi_more_1', v_c.total_charge_minor);

  select * into v_row from public.resource_items where id = v_item;
  assert v_row.status = 'funded', format('the bucket should be funded at its target, is %s', v_row.status);

  -- a funded bucket takes no more money, which is the state the owner hit
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  begin
    perform public.start_contribution(v_item, 1, 'key-more-2');
    raise exception 'expected a funded bucket to refuse more money';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%not accepting contributions%', v_err;

  -- so raise the ask: twenty hours, because the training run is longer than planned
  v_row := public.amend_item(v_item, jsonb_build_object('qty_target_scaled', 20), 'the training run needs 20 hours');

  -- the verdict follows the ask instead of sitting at 'funded' and lying
  assert v_row.status = 'open',
    format('raising the target on a funded bucket must reopen it, status is %s', v_row.status);

  -- and it is payable again, which is the whole point
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  v_c := public.start_contribution(v_item, 4, 'key-more-3');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_more_2', v_c.id, 'pi_more_2', v_c.total_charge_minor);

  assert chipin.qty_funded(v_item) = 14,
    format('expected 14 hours funded, got %s', chipin.qty_funded(v_item));

  -- and putting the ask back under the money makes it funded again
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_row := public.amend_item(v_item, jsonb_build_object('qty_target_scaled', 14), 'fourteen is enough');

  assert v_row.status = 'funded',
    format('lowering the target to what is funded must make it funded, status is %s', v_row.status);

  -- a closed bucket is a decision, not arithmetic, so the verdict does not move
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor,
     qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 972, 'a closed bucket', 'hour', 1, 260, 4, 'compute', 'h100')
  returning id into v_item;

  perform public.set_item_payees(v_item, array['gmicloud']);
  v_c := public.start_contribution(v_item, 2, 'key-more-4');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_more_3', v_c.id, 'pi_more_3', v_c.total_charge_minor);

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform public.close_item(v_item, 'not this one');
  v_row := public.amend_item(v_item, jsonb_build_object('qty_target_scaled', 8), 'more hours');
  assert v_row.status = 'closed',
    format('closing is a decision, so a target change must not reopen it, status is %s', v_row.status);

  -- ---------------------------------------------- the project's own terms ---
  insert into public.projects
    (owner_id, slug, title, tagline, status, published_at, kind, beneficiary_kind, beneficiary_name, ends_at)
  values (v_builder, 'amend-shower', 'Ada is turning one', 'a small shower', 'live', now(),
          'event', 'child', 'Ada', current_date + 5)
  returning id into v_reg;

  select count(*) into v_events from chipin.domain_events
  where type = 'project.amended' and aggregate_id = v_reg;

  -- the event moved, so the deadline moves
  select * into v_prec from public.amend_project(
    v_reg, jsonb_build_object('ends_at', (current_date + 20)::text), 'the shower moved two weeks');

  assert v_prec.ends_at = current_date + 20,
    format('expected the deadline at +20, got %s', v_prec.ends_at);

  select * into v_prec from public.v_project_amendments where project_id = v_reg;
  assert v_prec is not null, 'moving a deadline must be recorded';
  assert (v_prec.changes -> 0 ->> 'field') = 'ends_at', format('wrong field recorded: %s', v_prec.changes);
  assert (v_prec.changes -> 0 ->> 'from')::date = current_date + 5, 'the record must hold the old date';
  assert (v_prec.changes -> 0 ->> 'to')::date = current_date + 20, 'the record must hold the new date';
  assert v_prec.reason = 'the shower moved two weeks', 'the reason must be kept';
  assert v_prec.amended_by = v_builder, 'the record must say who';

  select count(*) into v_n from chipin.domain_events
  where type = 'project.amended' and aggregate_id = v_reg;
  assert v_n = v_events + 1, format('the move must be announced once, got %s new', v_n - v_events);

  -- the words are always the owner's
  perform public.amend_project(v_reg, jsonb_build_object('title', 'Ada turns one', 'tagline', 'one'), null);
  select count(*) into v_n from chipin.project_amendments where project_id = v_reg;
  assert v_n = 2, format('expected two amendments, got %s', v_n);

  -- ------------------------------------------------- what a date may not do ---
  begin
    perform public.amend_project(v_reg, jsonb_build_object('ends_at', (current_date - 1)::text), 'nope');
    raise exception 'expected a date in the past to be refused';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%already passed%', v_err;

  -- a registry the clock already ended cannot be revived by moving its date.
  -- building that state needs the 0035 guard off: it stops a person setting a
  -- past date, not time producing one.
  set local session_replication_role = replica;
  update public.projects set ends_at = current_date - 1 where id = v_reg;
  set local session_replication_role = origin;
  begin
    perform public.amend_project(v_reg, jsonb_build_object('ends_at', (current_date + 30)::text), 'nope');
    raise exception 'expected an ended registry to refuse a new date';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%already ended%', v_err;

  -- and a project chipin has no deadline to move at all
  begin
    perform public.amend_project(v_proj, jsonb_build_object('ends_at', (current_date + 30)::text), 'nope');
    raise exception 'expected a project chipin to refuse an end date';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%no end date%', v_err;

  -- ------------------------------------------------------- what may not move ---
  begin
    perform public.amend_project(v_reg, jsonb_build_object('beneficiary_kind', 'self'), 'nope');
    raise exception 'expected the beneficiary to be refused';
  exception when sqlstate '22023' then
    v_err := sqlerrm;
  end;
  assert v_err like '%cannot change beneficiary_kind%', v_err;

  begin
    perform public.amend_project(v_reg, '{}'::jsonb, 'nope');
    raise exception 'expected an empty patch to be refused';
  exception when sqlstate '22023' then
    null;
  end;

  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  begin
    perform public.amend_project(v_reg, jsonb_build_object('title', 'mine now'), 'nope');
    raise exception 'expected a stranger to be refused';
  exception when insufficient_privilege then
    null;
  end;
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  -- the history cannot be rewritten
  begin
    update chipin.project_amendments set reason = 'tidied' where project_id = v_reg;
    raise exception 'expected the log to refuse an update';
  exception when sqlstate '23514' then
    null;
  end;

  -- ---------------------------------------------------- the ledger is untouched ---
  if (select coalesce(sum(balance_minor), 0) from chipin.v_account_balances) <> 0 then
    raise exception 'amending terms must not move money';
  end if;

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  raise notice 'project amendments: all assertions passed';
end $$;

\echo 'project amendments: all assertions passed'
