-- ============================================================================
-- Fixtures shared by the test files.
-- One builder, one stranger, one live project with two items, one draft project.
-- ============================================================================

create schema if not exists tests;
create table if not exists tests.ctx (k text primary key, v text not null);

create or replace function tests.id(p_key text)
returns uuid language sql stable as $$
  select v::uuid from tests.ctx where k = p_key;
$$;

truncate tests.ctx;

-- test-only: the RLS suite runs as anon/authenticated and needs the fixture ids
grant usage on schema tests to anon, authenticated;
grant select on tests.ctx to anon, authenticated;
grant execute on function tests.id(text) to anon, authenticated;

do $$
declare
  v_builder     uuid := '11111111-1111-1111-1111-111111111111';
  v_stranger    uuid := '22222222-2222-2222-2222-222222222222';
  v_proj        uuid;
  v_draft       uuid;
  v_item_gpu    uuid;
  v_item_month  uuid;
  v_item_draft  uuid;
begin
  insert into auth.users (id, email) values
    (v_builder,  'builder@chipin.test'),
    (v_stranger, 'stranger@chipin.test');

  perform set_config('request.jwt.claim.role', 'authenticated', true);

  perform set_config('request.jwt.claim.sub', v_builder::text, true);
  perform public.create_profile('builder', 'Builder');

  perform set_config('request.jwt.claim.sub', v_stranger::text, true);
  perform public.create_profile('stranger', 'Stranger');

  -- live project, $4.00 GPU hour x 6 hours, plus a $25/month x 3 months item
  insert into public.projects (owner_id, slug, title, tagline, status, published_at)
  values (v_builder, 'gpu-weekend', 'Weekend GPU run', 'Fine-tune the thing', 'live', now())
  returning id into v_proj;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
  values (v_proj, 0, 'H100 training hours', 'GPU hour', 1000, 400, 6000)
  returning id into v_item_gpu;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
  values (v_proj, 1, 'Database hosting', 'month', 1000, 2500, 3000)
  returning id into v_item_month;

  -- draft project, must stay invisible to strangers
  insert into public.projects (owner_id, slug, title, status)
  values (v_builder, 'secret-draft', 'Secret draft', 'draft')
  returning id into v_draft;

  insert into public.resource_items
    (project_id, position, title, unit_label, unit_scale, unit_price_minor, qty_target_scaled)
  values (v_draft, 0, 'Draft item', 'GPU hour', 1000, 400, 1000)
  returning id into v_item_draft;

  insert into tests.ctx (k, v) values
    ('builder', v_builder::text),
    ('stranger', v_stranger::text),
    ('project', v_proj::text),
    ('draft_project', v_draft::text),
    ('item_gpu', v_item_gpu::text),
    ('item_month', v_item_month::text),
    ('item_draft', v_item_draft::text);

  perform set_config('request.jwt.claim.role', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
end $$;
