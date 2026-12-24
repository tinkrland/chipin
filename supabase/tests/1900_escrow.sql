-- ============================================================================
-- 1900 :: per-item escrow
-- ----------------------------------------------------------------------------
-- the claim this slice makes is narrow and testable: money that lands on an
-- item can only leave that item, and only towards the kind of place its route
-- allows. the assertions below are written to fail if anyone ever reintroduces
-- a shared pot, a route that does not bind, or a negative balance that hides
-- itself.
-- ============================================================================
\set ON_ERROR_STOP on

do $$
declare
  v_proj     uuid := tests.id('project');
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');
  v_gpu      uuid := tests.id('item_gpu');

  v_a        uuid;   -- vendor_direct bucket, funded
  v_b        uuid;   -- vendor_direct bucket, never funded
  v_reimb    uuid;   -- reimbursement bucket, funded
  v_ext      uuid;   -- external bucket, cannot hold money
  v_draft    uuid;   -- for the view's draft filter

  v_c        public.contributions;
  v_res      record;
  v_row      chipin.disbursements;
  v_err      text;
  v_escrow   bigint;
  v_n        integer;
  v_imbal    bigint;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);

  -- ------------------------------------------------------------- fixtures ---
  -- one row at a time: RETURNING into a single variable rejects a batch.
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind
  ) values (v_proj, 71, 'escrow probe a', 'hour', 1000, 1000, 20000, 'compute')
  returning id into v_a;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind
  ) values (v_proj, 72, 'escrow probe b', 'hour', 1000, 1000, 20000, 'compute')
  returning id into v_b;

  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind
  ) values (v_proj, 73, 'escrow probe r', 'item', 1000, 1000, 20000, 'object')
  returning id into v_reimb;

  -- a savings bucket names a person (0022), so the registry has to say who.
  update public.projects set beneficiary_kind = 'self', beneficiary_name = 'the builder'
  where id = v_proj;

  -- an external bucket: chipin holds no money for it at all
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind, external_url
  ) values (
    v_proj, 74, 'escrow probe ext', 'plan', 1000, 1000, 20000, 'savings',
    'https://example.com/529'
  )
  returning id into v_ext;

  -- ------------------------------------- 1. capture lands on the item ------
  -- two $10 contributions on bucket a. they must not touch bucket b, which is
  -- the whole claim: there is no pot for them to share.
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);

  v_c := public.start_contribution(v_a, 10000, 'key-escrow-0001');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_res from public.apply_payment_event('stripe', 'evt_esc_1', v_c.id, 'pi_esc_1', v_c.total_charge_minor);
  assert v_res.applied, 'the first capture must apply';

  assert chipin.item_escrow_minor(v_a) = 10000,
    format('bucket a should hold $10.00, holds %s', chipin.item_escrow_minor(v_a));
  assert chipin.item_escrow_minor(v_b) = 0,
    format('bucket b must be untouched, holds %s', chipin.item_escrow_minor(v_b));

  -- the old pooled account must stay empty, or the pot is back
  assert coalesce((select balance_minor from chipin.v_account_balances
                    where account_code = 'project:' || v_proj::text || ':available'), 0) = 0,
    'nothing may credit the project pot';

  -- a second contribution, so there is enough to disburse and still leave some
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_c := public.start_contribution(v_a, 10000, 'key-escrow-0002');
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select * into v_res from public.apply_payment_event('stripe', 'evt_esc_2', v_c.id, 'pi_esc_2', v_c.total_charge_minor);
  assert chipin.item_escrow_minor(v_a) = 20000, 'bucket a should hold $20.00';

  -- ------------------------------------ 2. the books still balance --------
  select coalesce(sum(balance_minor), 0) into v_imbal from chipin.v_account_balances;
  assert v_imbal = 0, format('ledger does not balance by %s minor units', v_imbal);

  -- ------------------------------------------ 3. only the owner may ask ---
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  begin
    perform public.request_disbursement(
      v_a, 'vendor', 'https://example.com/invoice', 500, 'key-disb-owner-1');
    raise exception 'expected a stranger to be refused';
  exception when sqlstate '42501' then v_err := sqlerrm;
  end;
  assert v_err like '%only the owner%', format('unexpected error: %s', v_err);

  -- ------------------------------------- 4. and cannot overdraw the item --
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  begin
    perform public.request_disbursement(
      v_a, 'vendor', 'https://example.com/invoice', 20001, 'key-disb-over-1');
    raise exception 'expected an overdraw to be refused';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%only 20000%', format('the refusal must name the bound, got: %s', v_err);

  -- ------------------------------- 5. the destination must match the route --
  -- bucket a is compute: it pays a vendor. asking it to reimburse is the exact
  -- mistake that turns a purpose-bound gift back into cash.
  begin
    perform public.request_disbursement(
      v_a, 'reimbursement', 'https://example.com/receipt', 500, 'key-disb-kind-1');
    raise exception 'expected a vendor bucket to refuse a reimbursement';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%vendor_direct%', format('unexpected error: %s', v_err);

  -- ------------------------------ 6. a bucket with no funds pays nobody ----
  begin
    perform public.request_disbursement(
      v_ext, 'vendor', 'https://example.com/invoice', 100, 'key-disb-ext-1');
    raise exception 'expected an external bucket to refuse everything';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%external%', format('unexpected error: %s', v_err);

  -- -------------------------------- 7. an http destination is refused ------
  begin
    perform public.request_disbursement(
      v_a, 'vendor', 'http://example.com/invoice', 500, 'key-disb-http-1');
    raise exception 'expected an http destination to be refused';
  exception when sqlstate '23514' then null;
  end;

  -- ------------------------------------ 8. the request moves the money ----
  v_row := public.request_disbursement(
    v_a, 'vendor', 'https://example.com/invoice', 12000, 'key-disb-ok-0001');

  assert v_row.status = 'requested';
  assert v_row.amount_minor = 12000;
  assert chipin.item_escrow_minor(v_a) = 8000,
    format('the request must leave $8.00, escrow is %s', chipin.item_escrow_minor(v_a));
  assert chipin.account_balance_minor(
           'item:' || v_a::text || ':disbursed_pending',
           (select currency from public.projects where id = v_proj)) = 12000,
    'the money must sit in this item''s pending account, not a project one';

  -- ----------------------------- 9. a replay is the same row, not a second --
  v_escrow := chipin.item_escrow_minor(v_a);
  declare
    v_again chipin.disbursements;
  begin
    v_again := public.request_disbursement(
      v_a, 'vendor', 'https://example.com/invoice', 12000, 'key-disb-ok-0001');
    assert v_again.id = v_row.id, 'a replay must return the original request';
  end;
  assert chipin.item_escrow_minor(v_a) = v_escrow,
    'a replay must not move money twice';

  -- a key reused for a different amount is a bug, not a retry
  begin
    perform public.request_disbursement(
      v_a, 'vendor', 'https://example.com/invoice', 5000, 'key-disb-ok-0001');
    raise exception 'expected a reused key with a new amount to be refused';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%different disbursement%', format('unexpected error: %s', v_err);

  -- ------------------------------- 10. a settled disbursement is history ---
  perform set_config('request.jwt.claim.role', 'service_role', true);
  v_row := public.settle_disbursement(v_row.id, 'inv_123');
  assert v_row.status = 'settled';
  assert v_row.settled_at is not null;

  assert chipin.account_balance_minor(
           'item:' || v_a::text || ':disbursed_pending',
           (select currency from public.projects where id = v_proj)) = 0,
    'settling must empty the pending account';

  begin
    update chipin.disbursements set status = 'failed' where id = v_row.id;
    raise exception 'expected a settled disbursement to be frozen';
  exception when sqlstate '42501' then null;
  end;

  begin
    update chipin.disbursements set amount_minor = 1 where id = v_row.id;
    raise exception 'expected a disbursement amount to be immutable';
  exception when sqlstate '42501' then null;
  end;

  -- ------------------------------- 11. a failure returns the money home ---
  declare
    v_fail chipin.disbursements;
  begin
    v_fail := public.request_disbursement(
      v_a, 'vendor', 'https://example.com/invoice2', 5000, 'key-disb-fail-1');
    assert chipin.item_escrow_minor(v_a) = 3000, 'the pending request must reduce escrow';

    perform set_config('request.jwt.claim.role', 'service_role', true);
    v_fail := public.fail_disbursement(v_fail.id, 'vendor declined');
    assert v_fail.status = 'failed';
    assert v_fail.failure_reason = 'vendor declined';
    assert chipin.item_escrow_minor(v_a) = 8000,
      format('a failed disbursement must restore escrow, got %s', chipin.item_escrow_minor(v_a));
  end;

  -- ---------------------- 12. a refund after a disbursement is a debt -----
  -- the money is already with the vendor. refunding the backer must not be
  -- blocked, and must not be hidden: escrow goes negative and stays visible,
  -- which is what stops the same dollars being spent twice.
  select * into v_c from public.contributions
  where item_id = v_a and idempotency_key = 'key-escrow-0001';

  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.refund_contribution(v_c.id, 'backer changed their mind');

  assert chipin.item_escrow_minor(v_a) = -2000,
    format('escrow must go negative, got %s', chipin.item_escrow_minor(v_a));

  begin
    perform public.request_disbursement(
      v_a, 'vendor', 'https://example.com/invoice3', 100, 'key-disb-debt-1');
    raise exception 'expected a negative escrow to refuse further spending';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%only -2000%', format('the debt must be visible, got: %s', v_err);

  select coalesce(sum(balance_minor), 0) into v_imbal from chipin.v_account_balances;
  assert v_imbal = 0, 'still balanced after a negative escrow';

  -- --------------------------------------- 13. a refund-only bucket ------
  -- object/experience can be refund_only. such a bucket may hold money but must
  -- never pay it out, which is a different refusal from an external bucket.
  declare
    v_ro uuid;
  begin
    insert into public.resource_items (
      project_id, position, title, unit_label, unit_scale, unit_price_minor,
      qty_target_scaled, gift_kind, disbursement_route
    ) values (
      v_proj, 75, 'escrow probe refund only', 'item', 1000, 1000, 20000,
      'experience', 'refund_only'
    )
    returning id into v_ro;

    perform set_config('request.jwt.claim.role', 'authenticated', true);
    perform set_config('request.jwt.claim.sub', v_builder::text, true);
    begin
      perform public.request_disbursement(
        v_ro, 'reimbursement', 'https://example.com/receipt', 100, 'key-disb-ro-1');
      raise exception 'expected a refund_only bucket to pay nobody';
    exception when sqlstate '22023' then v_err := sqlerrm;
    end;
    assert v_err like '%refund_only%', format('unexpected error: %s', v_err);
  end;

  -- ---------------------------------- 14. the view answers for the ui ----
  select escrow_minor into v_escrow from public.v_item_escrow where item_id = v_a;
  assert v_escrow = -2000, format('the view must show the debt, got %s', v_escrow);

  select settled_minor into v_escrow from public.v_item_escrow where item_id = v_a;
  assert v_escrow = 12000, format('the view must show what actually left, got %s', v_escrow);

  select count(*) into v_n from public.v_item_escrow where item_id = v_b;
  assert v_n = 1, 'a live bucket appears in the view even with no money';

  -- the view is public, so it must not leak a draft project's buckets. this
  -- uses its own draft rather than flipping the shared fixture, which has its
  -- own published-state rules.
  declare
    v_draft_proj uuid;
    v_draft_item uuid;
  begin
    insert into public.projects (owner_id, slug, title, currency, status)
    values (v_builder, 'escrow-draft-probe', 'draft probe', 'USD', 'draft')
    returning id into v_draft_proj;

    insert into public.resource_items (
      project_id, position, title, unit_label, unit_scale, unit_price_minor,
      qty_target_scaled, gift_kind
    ) values (v_draft_proj, 1, 'draft probe', 'hour', 1000, 1000, 20000, 'compute')
    returning id into v_draft_item;

    select count(*) into v_n from public.v_item_escrow where item_id = v_draft_item;
    assert v_n = 0, 'a draft project must not be visible';
  end;

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);

  raise notice 'per-item escrow: all assertions passed';
end $$;
