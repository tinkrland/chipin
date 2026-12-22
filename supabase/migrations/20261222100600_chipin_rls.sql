-- ============================================================================
-- chipin.build :: 0007 :: row level security + privileges
-- ----------------------------------------------------------------------------
-- Posture: the API can read the public surface and write only its own rows.
-- Everything that touches money, progress or the ledger is reachable ONLY
-- through a SECURITY DEFINER RPC.
--
-- Note there is deliberately NO insert policy on contributions. Direct
-- PostgREST writes to that table are impossible for every role: a row can only
-- come into existence through start_contribution(), which is the only place
-- that computes a price.
-- ============================================================================

alter table public.profiles          enable row level security;
alter table public.projects          enable row level security;
alter table public.resource_items    enable row level security;
alter table public.provider_presets  enable row level security;
alter table public.contributions     enable row level security;
alter table public.build_logs        enable row level security;

-- ---------------------------------------------------------------- profiles --
drop policy if exists profiles_select_all on public.profiles;
create policy profiles_select_all on public.profiles
  for select using (true);

drop policy if exists profiles_insert_self on public.profiles;
create policy profiles_insert_self on public.profiles
  for insert with check (id = auth.uid());

drop policy if exists profiles_update_self on public.profiles;
create policy profiles_update_self on public.profiles
  for update using (id = auth.uid()) with check (id = auth.uid());

-- ----------------------------------------------------------------- projects --
drop policy if exists projects_select_visible on public.projects;
create policy projects_select_visible on public.projects
  for select using (status <> 'draft' or owner_id = auth.uid());

drop policy if exists projects_insert_own on public.projects;
create policy projects_insert_own on public.projects
  for insert with check (owner_id = auth.uid() and status = 'draft');

drop policy if exists projects_update_own on public.projects;
create policy projects_update_own on public.projects
  for update using (owner_id = auth.uid()) with check (owner_id = auth.uid());

drop policy if exists projects_delete_own_draft on public.projects;
create policy projects_delete_own_draft on public.projects
  for delete using (owner_id = auth.uid() and status = 'draft');

-- ----------------------------------------------------------- resource items --
drop policy if exists resource_items_select_visible on public.resource_items;
create policy resource_items_select_visible on public.resource_items
  for select using (
    exists (
      select 1 from public.projects p
      where p.id = resource_items.project_id
        and (p.status <> 'draft' or p.owner_id = auth.uid())
    )
  );

drop policy if exists resource_items_write_owner on public.resource_items;
create policy resource_items_write_owner on public.resource_items
  for all using (
    exists (
      select 1 from public.projects p
      where p.id = resource_items.project_id and p.owner_id = auth.uid()
    )
  ) with check (
    exists (
      select 1 from public.projects p
      where p.id = resource_items.project_id and p.owner_id = auth.uid()
    )
  );

-- --------------------------------------------------------- provider presets --
drop policy if exists provider_presets_select_all on public.provider_presets;
create policy provider_presets_select_all on public.provider_presets
  for select using (is_active);

-- ------------------------------------------------------------ contributions --
-- Backers see their own; builders see everything on their own projects.
drop policy if exists contributions_select_own_or_owner on public.contributions;
create policy contributions_select_own_or_owner on public.contributions
  for select using (
    contributor_id = auth.uid()
    or exists (
      select 1 from public.projects p
      where p.id = contributions.project_id and p.owner_id = auth.uid()
    )
  );

-- --------------------------------------------------------------- build logs --
drop policy if exists build_logs_select_visible on public.build_logs;
create policy build_logs_select_visible on public.build_logs
  for select using (
    exists (
      select 1 from public.projects p
      where p.id = build_logs.project_id
        and (p.status <> 'draft' or p.owner_id = auth.uid())
    )
  );

drop policy if exists build_logs_write_owner on public.build_logs;
create policy build_logs_write_owner on public.build_logs
  for all using (
    author_id = auth.uid()
    and exists (
      select 1 from public.projects p
      where p.id = build_logs.project_id and p.owner_id = auth.uid()
    )
  ) with check (
    author_id = auth.uid()
    and exists (
      select 1 from public.projects p
      where p.id = build_logs.project_id and p.owner_id = auth.uid()
    )
  );

-- ============================================================================
-- Privileges
-- ============================================================================
revoke all on public.contributions from anon;
revoke all on public.contributions from authenticated;
grant select on public.contributions to authenticated;

revoke insert, update, delete on public.provider_presets from anon, authenticated;
revoke insert, update, delete on public.v_item_progress from anon, authenticated;
revoke insert, update, delete on public.v_project_summary from anon, authenticated;

grant select on public.v_item_progress to anon, authenticated;
grant select on public.v_project_summary to anon, authenticated;

grant select on public.profiles, public.projects, public.resource_items, public.build_logs
  to anon, authenticated;
grant insert, update, delete on public.projects, public.resource_items, public.build_logs
  to authenticated;
grant insert, update on public.profiles to authenticated;

-- RPC surface. Functions default to EXECUTE for PUBLIC, so revoke first.
do $$
declare
  fn text;
begin
  foreach fn in array array[
    'public.create_profile(text, text)',
    'public.quote_contribution(uuid, bigint)',
    'public.quote_contribution_for_amount(uuid, bigint)',
    'public.start_contribution(uuid, bigint, text, text, boolean, text)',
    'public.item_progress(uuid)',
    'public.apply_payment_event(text, text, uuid, text, bigint, jsonb)',
    'public.record_payment_failure(text, text, uuid, text, jsonb)',
    'public.refund_contribution(uuid, text)',
    'public.claim_expired_quotes(integer)',
    'public.set_updated_at()',
    'chipin.div_round_half_up(bigint, bigint)',
    'chipin.quote_minor(bigint, bigint, integer)',
    'chipin.units_for_minor(bigint, bigint, integer)',
    'chipin.progress_bp(bigint, bigint)',
    'chipin.qty_funded(uuid)',
    'chipin.amount_funded(uuid)',
    'chipin.is_service_role()',
    'chipin.require_service_role()',
    'chipin.emit_event(text, text, uuid, jsonb)',
    'chipin.post_ledger(public.chipin_ledger_txn_kind, uuid, uuid, text, text, text, text, bigint)',
    'chipin.forbid_mutation()',
    'chipin.assert_txn_balanced()',
    'chipin.enforce_contribution_transition()',
    'chipin.guard_contribution_immutable()',
    'chipin.guard_item_funding_terms()'
  ]
  loop
    begin
      execute format('revoke all on function %s from public, anon, authenticated', fn);
    exception when undefined_function then
      raise notice 'skip missing function %', fn;
    end;
  end loop;
end $$;

-- Public, rate-limitable reads and quoting.
grant execute on function public.quote_contribution(uuid, bigint) to anon, authenticated;
grant execute on function public.quote_contribution_for_amount(uuid, bigint) to anon, authenticated;
grant execute on function public.start_contribution(uuid, bigint, text, text, boolean, text) to anon, authenticated;
grant execute on function public.item_progress(uuid) to anon, authenticated;

-- Signed-in only.
grant execute on function public.create_profile(text, text) to authenticated;

-- Service role only (webhook worker, refunds, cron). The guard inside each
-- function re-checks auth.role(), so a misconfigured grant is not enough.
grant execute on function public.apply_payment_event(text, text, uuid, text, bigint, jsonb) to service_role;
grant execute on function public.record_payment_failure(text, text, uuid, text, jsonb) to service_role;
grant execute on function public.refund_contribution(uuid, text) to service_role;
grant execute on function public.claim_expired_quotes(integer) to service_role;
