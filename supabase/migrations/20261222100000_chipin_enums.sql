-- ============================================================================
-- chipin.build :: 0001 :: enums
-- ----------------------------------------------------------------------------
-- Every state a funding object can be in is an enum, not a text column.
-- An invalid transition should be impossible at the storage layer, not just
-- "not offered by the UI".
-- ============================================================================

do $$ begin
  create type public.chipin_project_status as enum ('draft', 'live', 'paused', 'archived');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.chipin_item_status as enum ('open', 'funded', 'closed');
exception when duplicate_object then null; end $$;

-- pending   -> quoted, awaiting provider confirmation
-- paid      -> provider confirmed, ledger written, counts toward progress
-- failed    -> provider declined / amount mismatch
-- expired   -> quote window elapsed, never paid
-- refunded  -> money returned, no longer counts toward progress
do $$ begin
  create type public.chipin_contribution_status as enum
    ('pending', 'paid', 'failed', 'expired', 'refunded');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.chipin_preset_category as enum
    ('compute', 'database', 'api', 'saas', 'storage', 'network', 'other');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.chipin_ledger_direction as enum ('debit', 'credit');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.chipin_ledger_txn_kind as enum ('contribution', 'refund', 'fee', 'payout');
exception when duplicate_object then null; end $$;
