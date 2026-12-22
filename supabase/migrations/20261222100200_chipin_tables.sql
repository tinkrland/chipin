-- ============================================================================
-- chipin.build :: 0003 :: domain tables
-- ----------------------------------------------------------------------------
-- profiles -> projects -> resource_items -> contributions -> build_logs
--
-- Design notes that matter:
--  * A resource item is a *unit rate* plus a *quantity target*. That pair is
--    the product. Everything else is presentation.
--  * A contribution stores BOTH the quantity it bought and the amount it cost,
--    frozen at insert time. Progress is never recomputed from a price that
--    could later change (see guard_item_funding_terms in 0005).
--  * Nothing caches "amount funded" on the item row. Progress is a SUM over
--    paid contributions, so a refund or a correction can never leave a stale
--    counter behind. Speed comes from an index, correctness comes from
--    deriving.
-- ============================================================================

-- ---------------------------------------------------------------- profiles --
create table if not exists public.profiles (
  id            uuid primary key references auth.users (id) on delete cascade,
  handle        text not null,
  display_name  text not null,
  bio           text,
  avatar_url    text,
  website_url   text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),

  constraint profiles_handle_format
    check (handle ~ '^[a-z0-9][a-z0-9_-]{2,29}$'),
  constraint profiles_display_name_len
    check (char_length(display_name) between 1 and 80),
  constraint profiles_bio_len
    check (bio is null or char_length(bio) <= 500),
  constraint profiles_handle_unique
    unique (handle)
);

comment on column public.profiles.handle is
  'Lowercase URL handle, immutable once set. Uniqueness is case-insensitive by construction.';

-- ---------------------------------------------------------------- projects --
create table if not exists public.projects (
  id              uuid primary key default gen_random_uuid(),
  owner_id        uuid not null references public.profiles (id) on delete cascade,
  slug            text not null,
  title           text not null,
  tagline         text,
  description     text,
  currency        text not null default 'USD',
  status          public.chipin_project_status not null default 'draft',
  allow_overflow  boolean not null default false,
  published_at    timestamptz,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),

  constraint projects_slug_format
    check (slug ~ '^[a-z0-9][a-z0-9-]{1,59}$'),
  constraint projects_title_len
    check (char_length(title) between 1 and 120),
  constraint projects_tagline_len
    check (tagline is null or char_length(tagline) <= 160),
  constraint projects_currency_format
    check (currency ~ '^[A-Z]{3}$'),
  constraint projects_slug_unique
    unique (slug),
  constraint projects_published_consistency
    check ((status = 'draft') = (published_at is null))
);

comment on column public.projects.currency is
  'ISO-4217. One currency per project; there is no FX inside a funding pool.';
comment on column public.projects.allow_overflow is
  'When false (default), a contribution that would push an item past its target is rejected.';

-- --------------------------------------------------------- provider presets --
create table if not exists public.provider_presets (
  id                          uuid primary key default gen_random_uuid(),
  slug                        text not null,
  name                        text not null,
  category                    public.chipin_preset_category not null,
  unit_label                  text not null,
  unit_scale                  integer not null default 1000,
  suggested_unit_price_minor  bigint not null,
  currency                    text not null default 'USD',
  provider_url                text,
  icon                        text,
  notes                       text,
  is_active                   boolean not null default true,
  created_at                  timestamptz not null default now(),

  constraint provider_presets_slug_format
    check (slug ~ '^[a-z0-9][a-z0-9-]{1,59}$'),
  constraint provider_presets_scale_valid
    check (unit_scale in (1, 10, 100, 1000, 10000)),
  constraint provider_presets_price_valid
    check (suggested_unit_price_minor > 0 and suggested_unit_price_minor <= 1000000000),
  constraint provider_presets_slug_unique
    unique (slug)
);

comment on table public.provider_presets is
  'One-click resource presets (a GPU hour, a month of Postgres). Reference data, public read, service-role write.';

-- ----------------------------------------------------------- resource items --
create table if not exists public.resource_items (
  id                  uuid primary key default gen_random_uuid(),
  project_id          uuid not null references public.projects (id) on delete cascade,
  provider_preset_id  uuid references public.provider_presets (id) on delete set null,
  position            integer not null default 0,
  title               text not null,
  description         text,
  unit_label          text not null,
  unit_scale          integer not null default 1000,
  unit_price_minor    bigint not null,
  qty_target_scaled   bigint not null,
  status              public.chipin_item_status not null default 'open',
  external_ref        text,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),

  constraint resource_items_title_len
    check (char_length(title) between 1 and 120),
  constraint resource_items_unit_label_len
    check (char_length(unit_label) between 1 and 40),
  constraint resource_items_scale_valid
    check (unit_scale in (1, 10, 100, 1000, 10000)),
  -- Upper bounds exist so unit_price_minor * qty_target_scaled can never
  -- overflow int8 inside the pure math functions.
  constraint resource_items_price_valid
    check (unit_price_minor > 0 and unit_price_minor <= 1000000000),
  constraint resource_items_target_valid
    check (qty_target_scaled > 0 and qty_target_scaled <= 1000000000),
  constraint resource_items_position_unique
    unique (project_id, position) deferrable initially deferred
);

comment on column public.resource_items.unit_scale is
  'Scaled-quantity denominator. 1000 means qty is stored in milli-units, so 6 hours = 6000.';
comment on column public.resource_items.unit_price_minor is
  'Price of ONE whole unit, in minor currency units. $4.00/hour = 400.';

-- ------------------------------------------------------------ contributions --
create table if not exists public.contributions (
  id                 uuid primary key default gen_random_uuid(),
  project_id         uuid not null references public.projects (id) on delete cascade,
  item_id            uuid not null references public.resource_items (id) on delete restrict,
  contributor_id     uuid references public.profiles (id) on delete set null,
  contributor_email  text,
  contributor_scope  text generated always as
                       (coalesce(contributor_id::text, lower(contributor_email))) stored,
  is_anonymous       boolean not null default false,
  qty_scaled         bigint not null,
  amount_minor       bigint not null,
  currency           text not null,
  status             public.chipin_contribution_status not null default 'pending',
  idempotency_key    text not null,
  quote_expires_at   timestamptz not null,
  message            text,
  provider           text,
  provider_ref       text,
  failure_code       text,
  created_at         timestamptz not null default now(),
  paid_at            timestamptz,
  refunded_at        timestamptz,

  constraint contributions_qty_valid     check (qty_scaled > 0),
  constraint contributions_amount_valid  check (amount_minor > 0),
  constraint contributions_currency_format check (currency ~ '^[A-Z]{3}$'),
  constraint contributions_identity_present
    check (contributor_id is not null or contributor_email is not null),
  constraint contributions_email_format
    check (contributor_email is null or contributor_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  constraint contributions_idempotency_len
    check (char_length(idempotency_key) between 8 and 100),
  constraint contributions_message_len
    check (message is null or char_length(message) <= 500),
  constraint contributions_paid_at_consistency
    check (paid_at is not null or status in ('pending', 'failed', 'expired')),
  constraint contributions_refunded_at_consistency
    check ((status = 'refunded') = (refunded_at is not null)),
  -- The idempotency guarantee: one key per contributor identity, forever.
  constraint contributions_idempotency_unique
    unique (contributor_scope, idempotency_key)
);

comment on column public.contributions.qty_scaled is
  'Frozen at quote time. Never recomputed from the item price.';
comment on column public.contributions.amount_minor is
  'Frozen at quote time and must match the provider capture exactly.';
comment on column public.contributions.contributor_scope is
  'Generated: signed-in user id, or lowercased email for guest backers. Scopes idempotency keys.';

-- --------------------------------------------------------------- build logs --
create table if not exists public.build_logs (
  id            uuid primary key default gen_random_uuid(),
  project_id    uuid not null references public.projects (id) on delete cascade,
  item_id       uuid references public.resource_items (id) on delete set null,
  author_id     uuid not null references public.profiles (id) on delete cascade,
  title         text not null,
  body          text,
  artifact_url  text,
  created_at    timestamptz not null default now(),

  constraint build_logs_title_len
    check (char_length(title) between 1 and 140)
);

comment on table public.build_logs is
  'The closing of the loop: what the funded run actually produced.';

-- ------------------------------------------------------------- indexes ------
create index if not exists projects_owner_idx
  on public.projects (owner_id);
create index if not exists projects_live_idx
  on public.projects (status) where status = 'live';
create index if not exists resource_items_project_idx
  on public.resource_items (project_id, position);
create index if not exists contributions_item_paid_idx
  on public.contributions (item_id) where status = 'paid';
create index if not exists contributions_contributor_idx
  on public.contributions (contributor_id, created_at desc);
create index if not exists contributions_pending_expiry_idx
  on public.contributions (quote_expires_at) where status = 'pending';
create index if not exists build_logs_project_idx
  on public.build_logs (project_id, created_at desc);
