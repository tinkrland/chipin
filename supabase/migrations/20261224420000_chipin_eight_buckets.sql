-- ============================================================================
-- 0042. the buckets are the eight a builder actually shops in
-- ----------------------------------------------------------------------------
-- 0041 split the shelf into groups and subheadings and then guessed the groups:
-- infrastructure, renewable, api, saas. the owner's list replaces them, and it
-- does not merely rename: a domain stops being a renewable and joins dns and
-- egress under edge and network, while compute and api credits turn out to be
-- the same shelf because a person shopping for a training run and a person
-- shopping for credit packs are buying the same thing.
--
-- so the groups are data, not a guess, and they carry the two things the owner
-- wrote down with them: what belongs in each bucket, and how a unit is usually
-- framed. both are text rather than an enum, because they are the owner's words
-- about a shelf, not a rule the database can enforce.
--
-- three categories are added so the new buckets can actually be filled later.
-- buffer and fees gets none: it is a reserve rather than a purchase, and it
-- needs a route decision before it needs a category.
-- ============================================================================

alter type public.chipin_preset_category add value if not exists 'vps';
alter type public.chipin_preset_category add value if not exists 'license';
alter type public.chipin_preset_category add value if not exists 'hardware';

alter table chipin.bucket_groups
  add column if not exists what_belongs text,
  add column if not exists unit_hint text;

-- park the existing rows first: position is unique, so a group cannot move into
-- a slot another group is still sitting in
update chipin.bucket_groups set position = position + 1000;

insert into chipin.bucket_groups (slug, label, position, what_belongs, unit_hint) values
  ('burst-ai-compute', 'burst / ai compute', 1,
   'fine-tuning, eval jobs, batch inference, llm and api credits',
   'gpu hours, run blocks, credit packs'),
  ('persistent-nodes', 'persistent nodes (vps)', 2,
   'always-on vms, dedicated and bare metal boxes, worker droplets',
   'node months, vcpu and ram months'),
  ('data-and-state', 'data & state', 3,
   'managed postgres and supabase, redis, object storage, backups',
   'instance months, gb months'),
  ('saas-dev-seats', 'saas & dev seats', 4,
   'ci/cd, monitoring, repos, error trackers, seats',
   'seat months, plan months'),
  ('edge-network', 'edge & network', 5,
   'domains, dns, cdn and egress, email and auth quotas',
   'domain years, usage blocks'),
  ('perms-licensure', 'perms & licensure', 6,
   'software licenses, api and commercial permits, store and app fees, filings',
   'license years, seat permits, filing fees'),
  ('lab-hardware', 'lab / hardware', 7,
   'dev boards, sensors, cables, bench parts',
   'units, bom lines'),
  ('buffer-fees', 'buffer & fees', 8,
   'payment fees, fx and tax drift, overage reserve',
   'reserve block, percent'),
  ('other', 'other', 99,
   'anything the eight do not name',
   null)
on conflict (slug) do update
   set label = excluded.label,
       position = excluded.position,
       what_belongs = excluded.what_belongs,
       unit_hint = excluded.unit_hint;

-- every category that existed already keeps its row and only changes shelf.
-- a template points at the category, so deleting and reinserting these would
-- break the templates that are already filed.
update chipin.bucket_subgroups set group_slug = 'burst-ai-compute', label = 'compute',      position = 1 where category = 'compute';
update chipin.bucket_subgroups set group_slug = 'burst-ai-compute', label = 'api credits',  position = 2 where category = 'api';
update chipin.bucket_subgroups set group_slug = 'data-and-state',   label = 'database',     position = 1 where category = 'database';
update chipin.bucket_subgroups set group_slug = 'data-and-state',   label = 'object storage', position = 2 where category = 'storage';
update chipin.bucket_subgroups set group_slug = 'saas-dev-seats',   label = 'subscriptions', position = 1 where category = 'saas';
update chipin.bucket_subgroups set group_slug = 'edge-network',     label = 'domain',       position = 1 where category = 'domain';
update chipin.bucket_subgroups set group_slug = 'edge-network',     label = 'dns',          position = 2 where category = 'dns';
update chipin.bucket_subgroups set group_slug = 'edge-network',     label = 'networking',   position = 3 where category = 'network';
update chipin.bucket_subgroups set group_slug = 'other',            label = 'other',        position = 1 where category = 'other';

insert into chipin.bucket_subgroups (category, group_slug, label, position) values
  ('vps',      'persistent-nodes', 'node',     1),
  ('license',  'perms-licensure',  'license',  1),
  ('hardware', 'lab-hardware',     'hardware', 1)
on conflict (category) do update
   set group_slug = excluded.group_slug,
       label = excluded.label,
       position = excluded.position;

delete from chipin.bucket_groups
 where slug not in ('burst-ai-compute', 'persistent-nodes', 'data-and-state',
                    'saas-dev-seats', 'edge-network', 'perms-licensure',
                    'lab-hardware', 'buffer-fees', 'other');

-- a left join, because a bucket with nothing under it is a real state: buffer
-- and fees exists and has no subheading until a route decision gives it one
drop view if exists public.v_bucket_taxonomy;
create view public.v_bucket_taxonomy
with (security_invoker = false) as
select g.slug                        as group_slug,
       g.label                       as group_label,
       g.position                    as group_position,
       g.what_belongs,
       g.unit_hint,
       s.category,
       s.label                       as subgroup_label,
       s.position                    as subgroup_position,
       (select count(*)
          from chipin.bucket_templates t
         where t.category = s.category
           and t.is_active)          as shape_count,
       (select count(*)
          from chipin.bucket_templates t
         where t.category = s.category
           and t.is_active
           and exists (select 1 from public.payee_offers o
                        where o.resource_key = t.slug)) as populated_count
  from chipin.bucket_groups g
  left join chipin.bucket_subgroups s on s.group_slug = g.slug
 order by g.position, s.position;

comment on view public.v_bucket_taxonomy is
  'the shelf in the order a builder scans it: eight buckets, what belongs in each, and how a unit is usually framed. a bucket with no subheading is a bucket nothing can be filed under yet, which is shown rather than hidden.';

grant select on public.v_bucket_taxonomy to anon, authenticated, service_role;
