-- ============================================================================
-- 2700 :: a bucket has an exit
--
-- before 0032 the only ways out of a bucket were "reached the target" and
-- "refund everybody one contribution at a time". 'closed' was in the enum and
-- nothing set it, so a registry whose date passed kept taking money forever.
--
-- the assertions below are about the two things closing must not do: lose the
-- money it is holding, and spend money it does not have.
-- ============================================================================
do $$
declare
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');
  v_proj     uuid;
  v_item     uuid;
  v_spent    uuid;
  v_ful      uuid;
  v_c        public.contributions;
  v_pay      record;
  v_due      record;
  v_row      public.resource_items;
  v_err      text;
  v_n        integer;
  v_events   integer;
  v_closure  record;
  v_escrow_before bigint;
begin
  v_proj := tests.id('project');

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  -- ------------------------------------------------- a bucket half funded ---
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 801, 'ten hours of h100', 'hour', 1, 260, 10, 'compute', 'h100')
  returning id into v_item;

  perform public.set_item_payees(v_item, array['gmicloud']);

  v_c := public.start_contribution(v_item, 4, 'key-close-1');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_close_1', v_c.id, 'pi_close_1', v_c.total_charge_minor);

  if chipin.qty_funded(v_item) <> 4 then
    raise exception 'expected 4 hours funded, got %', chipin.qty_funded(v_item);
  end if;

  v_escrow_before := chipin.item_escrow_minor(v_item);

  -- ------------------------------------------------------ a hold to release ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  v_c := public.start_contribution(v_item, 2, 'key-close-hold-1');

  if v_c.status <> 'pending' or v_c.provider_session_id is not null then
    raise exception 'expected a sessionless pending hold, got % / %',
      v_c.status, v_c.provider_session_id;
  end if;

  -- ------------------------------------------------------- only the owner ---
  begin
    perform public.close_item(v_item, 'not mine');
    raise exception 'expected a stranger to be refused';
  exception when insufficient_privilege then
    null;
  end;

  -- ------------------------------------------------------------- closing ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  select count(*) into v_events from chipin.domain_events where type = 'item.closed';

  select * into v_row from public.close_item(v_item, 'the meetup was cancelled');

  if v_row.status <> 'closed' then
    raise exception 'expected the bucket closed, got %', v_row.status;
  end if;
  if v_row.closed_at is null then
    raise exception 'a closed bucket must record when';
  end if;
  if v_row.close_reason <> 'the meetup was cancelled' then
    raise exception 'expected the reason kept, got %', v_row.close_reason;
  end if;

  select count(*) into v_n from chipin.domain_events where type = 'item.closed';
  if v_n <> v_events + 1 then
    raise exception 'expected one item.closed event, got % new', v_n - v_events;
  end if;

  -- the hold was ours to release, and it is gone
  select count(*) into v_n from public.contributions
  where item_id = v_item and status = 'pending';
  if v_n <> 0 then
    raise exception 'closing must release sessionless holds, % still pending', v_n;
  end if;

  -- and the money it raised is untouched: closing refunds nobody
  if chipin.item_escrow_minor(v_item) <> v_escrow_before then
    raise exception 'closing must not move money: % before, % after',
      v_escrow_before, chipin.item_escrow_minor(v_item);
  end if;

  -- ------------------------------------------------------ closing twice ---
  select * into v_row from public.close_item(v_item, 'again');
  if v_row.status <> 'closed' or v_row.close_reason <> 'the meetup was cancelled' then
    raise exception 'closing twice must be a retry, not a rewrite (reason now %)', v_row.close_reason;
  end if;

  select count(*) into v_n from chipin.domain_events where type = 'item.closed';
  if v_n <> v_events + 1 then
    raise exception 'a retry must not emit a second event';
  end if;

  -- ------------------------------------------------- no new money, ever ---
  begin
    perform public.start_contribution(v_item, 1, 'key-close-after-1');
    raise exception 'expected a closed bucket to refuse contributions';
  exception when sqlstate '22023' then
    null;
  end;

  -- ------------------------------------- closing while a purchase is live ---
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled, gift_kind, resource_key)
  values (v_proj, 802, 'two more hours', 'hour', 1, 260, 4, 'compute', 'h100')
  returning id into v_spent;

  perform public.set_item_payees(v_spent, array['gmicloud']);
  v_c := public.start_contribution(v_spent, 2, 'key-close-2');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_pay from public.apply_payment_event(
    'stripe', 'evt_close_2', v_c.id, 'pi_close_2', v_c.total_charge_minor);

  perform public.request_disbursement(
    v_spent, 'vendor', 'gmicloud', 260, 'key-close-disb-1');

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);

  begin
    perform public.close_item(v_spent, 'too late');
    raise exception 'expected closing to refuse while a purchase is in flight';
  exception when sqlstate '22023' then
    get stacked diagnostics v_err = message_text;
    if v_err not like '%purchase is in flight%' then
      raise exception 'refused for the wrong reason: %', v_err;
    end if;
  end;

  -- cancel it, and then closing is allowed
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.fail_disbursement(
    (select id from chipin.disbursements where item_id = v_spent and status = 'requested'),
    'cancelled before close');

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  select * into v_row from public.close_item(v_spent, 'cancelled the buy too');
  if v_row.status <> 'closed' then
    raise exception 'closing should work once the purchase is cancelled, got %', v_row.status;
  end if;

  -- --------------------------------- a closed bucket can still be spent ---
  -- the point of closing is to stop funding, not to strand the money
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform public.add_item_proof(v_item, 'receipt', 'https://example.com/gmi-4-hours.pdf', '4 hours bought', 1040);

  select * into v_row from public.fulfil_item(v_item);
  if v_row.status <> 'fulfilled' then
    raise exception 'a closed bucket with money and proof should fulfil, got %', v_row.status;
  end if;

  -- fulfilled is still terminal
  begin
    perform public.close_item(v_item, 'nope');
    raise exception 'expected a fulfilled bucket to refuse closing';
  exception when sqlstate '22023' then
    null;
  end;
  begin
    update public.resource_items set status = 'closed' where id = v_item;
    raise exception 'expected a fulfilled bucket to stay fulfilled';
  exception when sqlstate '23514' then
    null;
  end;

  -- ------------------------------------------- the closure and the queue ---
  perform set_config('request.jwt.claim.role', 'service_role', true);

  select * into v_closure from public.v_item_closure where item_id = v_spent;
  if v_closure is null then
    raise exception 'a closed bucket must appear in the closure view';
  end if;
  if v_closure.paid_minor <> 520 then
    raise exception 'expected 520 paid into the closed bucket, got %', v_closure.paid_minor;
  end if;
  if v_closure.outstanding_minor <> 520 then
    raise exception 'nothing refunded yet, so 520 is outstanding, got %', v_closure.outstanding_minor;
  end if;
  if v_closure.escrow_minor <> 520 then
    raise exception 'the cancelled purchase must return the money, escrow is %', v_closure.escrow_minor;
  end if;

  select count(*) into v_n from public.v_item_refund_due where item_id = v_spent;
  if v_n <> 1 then
    raise exception 'expected one refund owed on the closed bucket, got %', v_n;
  end if;

  -- discharging it leaves the bucket closed, not reopened
  select * into v_due from public.v_item_refund_due where item_id = v_spent limit 1;
  perform public.refund_contribution(v_due.contribution_id, 'bucket closed');

  select i.* into v_row from public.resource_items i where i.id = v_spent;
  if v_row.status <> 'closed' then
    raise exception 'a refund must not reopen a closed bucket, status is %', v_row.status;
  end if;

  select count(*) into v_n from public.v_item_refund_due where item_id = v_spent;
  if v_n <> 0 then
    raise exception 'the queue must be empty once refunded, % left', v_n;
  end if;

  select * into v_closure from public.v_item_closure where item_id = v_spent;
  if v_closure.outstanding_minor <> 0 or v_closure.refunded_minor <> 520 then
    raise exception 'expected 520 refunded and 0 outstanding, got % / %',
      v_closure.refunded_minor, v_closure.outstanding_minor;
  end if;

  -- the record has to be coherent: closed means closed_at says when
  begin
    update public.resource_items set closed_at = null where id = v_spent;
    raise exception 'expected a closed bucket to require closed_at';
  exception when sqlstate '23514' then
    null;
  end;

  -- ---------------------------------------------------- the ledger holds ---
  select coalesce(sum(balance_minor), 0) into v_escrow_before from chipin.v_account_balances;
  if v_escrow_before <> 0 then
    raise exception 'the ledger must balance after a close and a refund, got %', v_escrow_before;
  end if;

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
  raise notice '2700 item closure: all assertions passed';
end $$;

\echo 'item closure: all assertions passed'
