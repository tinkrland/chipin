-- ============================================================================
-- 0041. buckets are groups with subheadings
-- ----------------------------------------------------------------------------
-- the flat category enum was doing two jobs at once: it was the shelf heading
-- and the kind of thing, so "domain" had to be a heading of its own even though
-- nobody browses for a domain, they browse for something to renew.
--
-- so the taxonomy becomes two levels. a group is what a person scans for
-- (infrastructure, renewable, api, saas). a subgroup is what they pick inside
-- it (database, object storage, compute, networking, dns). a domain is a
-- renewable, not a group.
--
-- the enum stays as the subgroup key rather than being replaced: gift kinds,
-- bucket templates and the money rules already speak in these values, and
-- renaming a vocabulary to fix a layout is how invariants get lost. what is new
-- is that every value must now belong to a group, enforced by a foreign key
-- rather than by remembering.
-- ============================================================================

-- dns and domain are things a builder lists and a backer funds, and neither
-- existed as a subgroup because the flat enum had no room for them
alter type public.chipin_preset_category add value if not exists 'dns';
alter type public.chipin_preset_category add value if not exists 'domain';

-- ------------------------------------------------------------- the groups ---
create table if not exists chipin.bucket_groups (
  slug       text primary key,
  label      text not null,
  position   integer not null,
  notes      text,
  created_at timestamptz not null default now(),

  constraint bucket_groups_slug_shape check (slug ~ '^[a-z][a-z0-9-]{1,39}$'),
  constraint bucket_groups_label_shape check (char_length(btrim(label)) between 1 and 60),
  constraint bucket_groups_position_unique unique (position)
);

comment on table chipin.bucket_groups is
  'the top level of the shelf: what a person scans for. a group holds subgroups.';

-- ---------------------------------------------------------- the subheadings ---
create table if not exists chipin.bucket_subgroups (
  category   public.chipin_preset_category primary key,
  group_slug text not null references chipin.bucket_groups (slug),
  label      text not null,
  position   integer not null,

  constraint bucket_subgroups_label_shape check (char_length(btrim(label)) between 1 and 60),
  constraint bucket_subgroups_position_unique unique (group_slug, position)
);

comment on table chipin.bucket_subgroups is
  'one row per category, so a category cannot exist without a heading to live under.';

-- ---------------------------------------------------------------- the seed ---
insert into chipin.bucket_groups (slug, label, position, notes) values
  ('infrastructure', 'infrastructure', 1, 'things a build runs on, metered by use'),
  ('renewable',      'renewable',      2, 'things that lapse and are paid again each term'),
  ('api',            'api',            3, 'credits spent against a model or a service'),
  ('saas',           'saas',           4, 'subscriptions that are bought by the month'),
  ('other',          'other',          5, 'a fallback, not a shelf anyone should browse')
on conflict (slug) do nothing;

insert into chipin.bucket_subgroups (category, group_slug, label, position) values
  ('compute',  'infrastructure', 'compute',        1),
  ('database', 'infrastructure', 'database',       2),
  ('storage',  'infrastructure', 'object storage', 3),
  ('network',  'infrastructure', 'networking',     4),
  ('dns',      'infrastructure', 'dns',            5),
  ('domain',   'renewable',      'domain',         1),
  ('api',      'api',            'api credits',    1),
  ('saas',     'saas',           'subscriptions',  1),
  ('other',    'other',          'other',          1)
on conflict (category) do nothing;

-- every category now belongs to a group by construction, so a template cannot
-- be filed under a heading that does not exist
alter table chipin.bucket_templates
  drop constraint if exists bucket_templates_category_known;
alter table chipin.bucket_templates
  add constraint bucket_templates_category_known
  foreign key (category) references chipin.bucket_subgroups (category);

-- ------------------------------------------------------------- the tree ---
create or replace view public.v_bucket_taxonomy
with (security_invoker = false) as
select
  g.slug     as group_slug,
  g.label    as group_label,
  g.position as group_position,
  s.category,
  s.label    as subgroup_label,
  s.position as subgroup_position,
  (select count(*)
     from chipin.bucket_templates t
    where t.category = s.category and t.is_active) as shape_count,
  (select count(*)
     from chipin.bucket_templates t
    where t.category = s.category and t.is_active
      and exists (select 1 from public.payee_offers o where o.resource_key = t.slug)) as populated_count
from chipin.bucket_groups g
join chipin.bucket_subgroups s on s.group_slug = g.slug;

comment on view public.v_bucket_taxonomy is
  'the shelf, in order: group, then subgroup, then how many shapes exist and how many a vendor sells yet.';

revoke all on public.v_bucket_taxonomy from public;
grant select on public.v_bucket_taxonomy to anon, authenticated, service_role;

-- --------------------------------------------- the table is not owner data ---
revoke all on table chipin.bucket_groups from public;
revoke all on table chipin.bucket_subgroups from public;
grant select on table chipin.bucket_groups to anon, authenticated, service_role;
grant select on table chipin.bucket_subgroups to anon, authenticated, service_role;
