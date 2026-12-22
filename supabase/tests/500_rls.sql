-- ============================================================================
-- 500 :: row level security and the API surface
-- Run as psql statements because RLS must be evaluated under a real role.
--
-- Pattern: expected-denial statements run with ON_ERROR_STOP off and their
-- output discarded; the assertion is psql's :ERROR flag. A failed assertion
-- forces a division by zero so the suite exits non-zero.
-- ============================================================================
\set ON_ERROR_STOP on
\set QUIET on

-- ---------------------------------------------------------------- as anon ---
set role anon;
set request.jwt.claim.role = 'anon';
set request.jwt.claim.sub = '';

select case when count(*) = 1 then 'true' else 'false' end as ok
  from public.projects \gset
\if :ok
\else
  \echo 'FAIL: anon should see exactly the one live project'
  select 1/0;
\endif

select case when count(*) = 2 then 'true' else 'false' end as ok
  from public.v_item_progress \gset
\if :ok
\else
  \echo 'FAIL: anon should see progress for the two live items'
  select 1/0;
\endif

select case when count(*) = 0 then 'true' else 'false' end as ok
  from public.resource_items
 where project_id = (select v::uuid from tests.ctx where k = 'draft_project') \gset
\if :ok
\else
  \echo 'FAIL: anon must not see draft items'
  select 1/0;
\endif

\set ON_ERROR_STOP off
\o /dev/null

-- the money table is closed to direct reads
select count(*) from public.contributions;
\if :ERROR
\else
  \set ON_ERROR_STOP on
  \o
  \echo 'FAIL: anon must not be able to read contributions'
  select 1/0;
\endif

-- and to the ledger schema
select count(*) from chipin.ledger_entries;
\if :ERROR
\else
  \set ON_ERROR_STOP on
  \o
  \echo 'FAIL: anon must not reach the ledger schema'
  select 1/0;
\endif

-- and closed to direct writes: the only way in is start_contribution()
insert into public.contributions
  (project_id, item_id, qty_scaled, amount_minor, currency, idempotency_key, quote_expires_at)
values (tests.id('project'), tests.id('item_gpu'), 1, 1, 'USD', 'sneaky-key-1', now());
\if :ERROR
\else
  \set ON_ERROR_STOP on
  \o
  \echo 'FAIL: anon must not be able to insert a contribution directly'
  select 1/0;
\endif

select public.refund_contribution(tests.id('item_gpu'));
\if :ERROR
\else
  \set ON_ERROR_STOP on
  \o
  \echo 'FAIL: anon must not be able to call refund_contribution'
  select 1/0;
\endif

select public.apply_payment_event('stripe', 'evt_sneaky', tests.id('item_gpu'), 'x', 1);
\if :ERROR
\else
  \set ON_ERROR_STOP on
  \o
  \echo 'FAIL: anon must not be able to apply a payment event'
  select 1/0;
\endif

-- a draft item is invisible even through the detail RPC
select * from public.item_progress(tests.id('item_draft'));
\if :ERROR
\else
  \set ON_ERROR_STOP on
  \o
  \echo 'FAIL: anon must not read a draft item through item_progress'
  select 1/0;
\endif

\o
\set ON_ERROR_STOP on

-- but quoting a live item works for a signed-out visitor
\o /dev/null
select * from public.quote_contribution(tests.id('item_gpu'), 1000);
\o
\if :ERROR
  \echo 'FAIL: anon must be able to quote a live item'
  select 1/0;
\endif

reset role;

-- ------------------------------------------------------- as a stranger ------
set role authenticated;
set request.jwt.claim.role = 'authenticated';
set request.jwt.claim.sub = '22222222-2222-2222-2222-222222222222';

select case when count(*) = 1 then 'true' else 'false' end as ok
  from public.projects \gset
\if :ok
\else
  \echo 'FAIL: a stranger should not see the draft project'
  select 1/0;
\endif

select case when count(*) = 0 then 'true' else 'false' end as ok
  from public.contributions \gset
\if :ok
\else
  \echo 'FAIL: a stranger must not see other people''s contributions'
  select 1/0;
\endif

update public.projects set title = 'hijacked' where slug = 'gpu-weekend';
select case when count(*) = 0 then 'true' else 'false' end as ok
  from public.projects where title = 'hijacked' \gset
\if :ok
\else
  \echo 'FAIL: a stranger must not edit someone else''s project'
  select 1/0;
\endif

reset role;

-- -------------------------------------------------------- as the builder ----
set role authenticated;
set request.jwt.claim.role = 'authenticated';
set request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';

select case when count(*) = 2 then 'true' else 'false' end as ok
  from public.projects \gset
\if :ok
\else
  \echo 'FAIL: the owner should see their own draft'
  select 1/0;
\endif

select case when count(*) = 1 then 'true' else 'false' end as ok
  from public.item_progress(tests.id('item_draft')) \gset
\if :ok
\else
  \echo 'FAIL: the owner should read progress on a draft item'
  select 1/0;
\endif

select case when count(*) = 1 then 'true' else 'false' end as ok
  from public.contributions where contributor_email = 'lurker@example.com' \gset
\if :ok
\else
  \echo 'FAIL: the owner should see guest contributions on their own project'
  select 1/0;
\endif

reset role;

\echo 'rls: all assertions passed'
