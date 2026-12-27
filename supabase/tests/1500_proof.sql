-- ============================================================================
-- 1500 :: proof
-- A receipt is the only thing standing between restricted money and cash.
-- ============================================================================

do $$
declare
  v_builder  uuid := tests.id('builder');
  v_stranger uuid := tests.id('stranger');
  v_proj     uuid;
  v_draft    uuid;
  v_a        uuid;
  v_b        uuid;
  v_c        public.contributions;
  v_p        chipin.item_proofs;
  v_err      text;
  v_n        integer;
begin
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform set_config('request.jwt.claim.sub', '', true);

  insert into public.projects (owner_id, slug, title, status, published_at)
  values (v_builder, 'proof-demo', 'Proof demo', 'live', now())
  returning id into v_proj;

  -- two $2.00 units, so the bucket is fundable in one go
  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
  values (v_proj, 0, 'Anthropic credits', 'USD of credit', 100, 100, 200)
  returning id into v_a;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
  values (v_proj, 1, 'Unfunded bucket', 'USD of credit', 100, 100, 200)
  returning id into v_b;

  -- ------------------------------------------------------- who may prove -----
  perform set_config('request.jwt.claim.role', 'anon', true);
  begin
    perform public.add_item_proof(v_a, 'receipt', 'https://example.com/r.pdf', null, null);
    raise exception 'expected an anon refusal';
  exception when sqlstate '42501' then null;
  end;

  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  begin
    perform public.add_item_proof(v_a, 'receipt', 'https://example.com/r.pdf', null, null);
    raise exception 'expected an owner-only refusal';
  exception when sqlstate '42501' then null;
  end;

  -- ------------------------------------------------------- what is a proof ---
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  begin
    perform public.add_item_proof(v_a, 'note', null, '   ', null);
    raise exception 'expected an empty proof to be refused';
  exception when sqlstate '23514' then null;
  end;

  begin
    perform public.add_item_proof(v_a, 'receipt', 'http://insecure.example.com/r.pdf', null, null);
    raise exception 'expected a plaintext link to be refused';
  exception when sqlstate '23514' then null;
  end;

  -- ------------------------------------------------ fulfilment needs both ---
  -- not funded yet
  v_p := public.add_item_proof(v_b, 'receipt', 'https://example.com/b.pdf', null, null);
  begin
    perform public.fulfil_item(v_b);
    raise exception 'expected an unfunded bucket to be unfulfillable';
  exception when sqlstate '23514' then v_err := sqlerrm;
  end;
  assert v_err like '%only a funded or closed bucket%', format('unexpected error: %s', v_err);

  -- fund bucket A to its target
  v_c := public.start_contribution(v_a, 200, 'key-proof-0001');
  assert v_c.amount_minor = 200, format('expected $2.00, got %s', v_c.amount_minor);
  perform set_config('request.jwt.claim.role', 'service_role', true);
  perform public.apply_payment_event('stripe', 'evt_proof_1', v_c.id, 'pi_proof_1', v_c.total_charge_minor);

  assert (select status from public.resource_items where id = v_a) = 'funded',
    'the bucket should be funded at target';

  -- funded, but nothing proves it was spent
  begin
    perform public.fulfil_item(v_a);
    raise exception 'expected fulfilment to require proof';
  exception when sqlstate '23514' then v_err := sqlerrm;
  end;
  assert v_err like '%needs proof%', format('unexpected error: %s', v_err);

  -- ---------------------------------------------------------- the loop closes
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  v_p := public.add_item_proof(
    v_a, 'receipt', 'https://console.anthropic.com/invoices/inv_123', 'topped up 20 dollars', 2000);
  assert v_p.submitted_by = v_builder;

  perform public.fulfil_item(v_a);
  assert (select status from public.resource_items where id = v_a) = 'fulfilled';

  -- terminal: spent money cannot be quietly reopened
  begin
    update public.resource_items set status = 'open' where id = v_a;
    raise exception 'expected a fulfilled bucket to stay fulfilled';
  exception when sqlstate '23514' then null;
  end;

  -- ------------------------------------------------ append-only, on purpose --
  begin
    update chipin.item_proofs set url = 'https://example.com/other.pdf' where id = v_p.id;
    raise exception 'expected proof to be append-only';
  exception when sqlstate '23514' then null;
  end;

  -- --------------------------------------------------------- what is public --
  perform set_config('request.jwt.claim.role', 'service_role', true);
  select count(*) into v_n from public.v_item_proofs where item_id = v_a;
  assert v_n = 1, format('the proof should be visible on a live project, got %s', v_n);

  insert into public.projects (owner_id, slug, title, status)
  values (v_builder, 'proof-draft', 'Proof draft', 'draft')
  returning id into v_draft;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
  values (v_draft, 0, 'Draft bucket', 'USD of credit', 100, 100, 200);

  insert into chipin.item_proofs (item_id, kind, url, submitted_by)
  select id, 'receipt', 'https://example.com/secret.pdf', v_builder
  from public.resource_items where project_id = v_draft;

  select count(*) into v_n from public.v_item_proofs pj where pj.project_slug = 'proof-draft';
  assert v_n = 0, 'a draft project must not leak its proofs';
end $$;

\echo 'proof: all assertions passed'
