-- ============================================================================
-- 1100 :: Connect onboarding state
-- The account is set once, the milestone is recorded once, and nothing here
-- is allowed to loosen the payout gate.
-- ============================================================================

do $$
declare
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');
  v_probe    uuid;
  v_proj     uuid := tests.id('project');
  v_p        public.profiles;
  v_err      text;
  v_status   record;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', '', true);

  -- 1. attaching is a server operation
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  begin
    perform public.attach_connect_account(v_stranger, 'acct_stranger_1');
    raise exception 'expected a service-role refusal';
  exception when sqlstate '42501' then null;
  end;

  -- 2. and needs a real profile
  perform set_config('request.jwt.claim.role', 'service_role', true);
  begin
    perform public.attach_connect_account(gen_random_uuid(), 'acct_nobody');
    raise exception 'expected a missing-profile refusal';
  exception when sqlstate 'P0002' then null;
  end;

  -- 3. attach
  v_p := public.attach_connect_account(v_stranger, 'acct_stranger_1');
  assert v_p.stripe_connect_id = 'acct_stranger_1';
  assert v_p.connect_updated_at is not null;

  -- 4. replaying the same account is a no-op, not an error
  v_p := public.attach_connect_account(v_stranger, 'acct_stranger_1');
  assert v_p.stripe_connect_id = 'acct_stranger_1';

  -- 5. a different account is refused
  begin
    perform public.attach_connect_account(v_stranger, 'acct_stranger_2');
    raise exception 'expected the account to be set once';
  exception when sqlstate '23505' then null;
  end;

  -- 6. and the table refuses a swap even without the RPC
  begin
    update public.profiles set stripe_connect_id = 'acct_other' where id = v_stranger;
    raise exception 'expected the guard trigger to refuse a swap';
  exception when sqlstate '23514' then null;
  end;

  -- 7. mirroring requires the account to already be attached
  begin
    perform public.set_connect_account(v_stranger, 'acct_not_attached', true, true);
    raise exception 'expected a mismatch refusal';
  exception when sqlstate '22023' then null;
  end;

  -- 8. the flags and the outstanding requirements land together
  v_p := public.set_connect_account(
    v_stranger, 'acct_stranger_1', true, false, false,
    array['external_account', 'business_profile.url'], 'requirements.pending_verification');
  assert v_p.connect_charges_enabled;
  assert not v_p.connect_payouts_enabled;
  assert v_p.connect_details_submitted = false;
  assert v_p.connect_requirements_due = array['external_account', 'business_profile.url'];
  assert v_p.connect_disabled_reason = 'requirements.pending_verification';
  assert v_p.connect_onboarded_at is null, 'onboarding is not done until payouts are enabled';

  -- 9. enabling payouts records the milestone
  v_p := public.set_connect_account(v_stranger, 'acct_stranger_1', true, true, true, null, null);
  assert v_p.connect_payouts_enabled;
  assert v_p.connect_details_submitted;
  assert v_p.connect_onboarded_at is not null;

  -- 10. a later restriction does not erase it
  v_p := public.set_connect_account(
    v_stranger, 'acct_stranger_1', false, false, true,
    array['external_account'], 'rejected.fraud');
  assert not v_p.connect_payouts_enabled;
  assert v_p.connect_onboarded_at is not null, 'the milestone survives a later restriction';

  -- 11. and the milestone cannot be rewritten
  begin
    update public.profiles set connect_onboarded_at = now() + interval '1 day' where id = v_stranger;
    raise exception 'expected the milestone to be frozen';
  exception when sqlstate '23514' then null;
  end;

  -- 12. the status view answers the only question the UI asks
  select * into v_status from chipin.v_connect_status where profile_id = v_builder;
  assert v_status.account_created;
  assert v_status.can_receive_payouts, 'the builder was onboarded in the payout suite';

  select * into v_status from chipin.v_connect_status where profile_id = v_stranger;
  assert not v_status.can_receive_payouts, 'a restricted account cannot be paid';
  assert v_status.requirements_outstanding = 1;

  -- 13. a reimbursement stays gated on the flag, not on the milestone
  -- since 0024 the money leaves per item, so the vehicle is a reimbursement
  -- bucket: that is the only route that pays the person rather than a vendor.
  insert into public.resource_items (
    project_id, position, title, unit_label, unit_scale, unit_price_minor,
    qty_target_scaled, gift_kind
  ) values (
    v_proj, 90, 'connect probe', 'hour', 1000, 1000, 5000, 'object'
  )
  returning id into v_probe;

  assert (select disbursement_route from public.resource_items where id = v_probe) = 'reimbursement',
    'an object bucket must derive to reimbursement';

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  begin
    perform public.request_disbursement(
      v_probe, 'reimbursement', 'https://example.com/receipt', 100, 'key-connect-0001');
    raise exception 'expected a stranger to be refused as an owner';
  exception when sqlstate '42501' then null;
  end;

  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.set_connect_account(v_builder, 'acct_test_123', true, false);
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  begin
    perform public.request_disbursement(
      v_probe, 'reimbursement', 'https://example.com/receipt', 100, 'key-connect-0002');
    raise exception 'expected onboarding to gate the reimbursement';
  exception when sqlstate '22023' then v_err := sqlerrm;
  end;
  assert v_err like '%onboarding%', format('unexpected error: %s', v_err);

  -- leave the suite in a sane state
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.set_connect_account(v_builder, 'acct_test_123', true, true);
end $$;

\echo 'connect: all assertions passed'
