-- ============================================================================
-- chipin.build :: 0033 :: a refund is a debt until it is settled
--
-- 0024 gave a disbursement two steps: the money leaves the item into
-- disbursed_pending, and only then does a worker post it to clearing once the
-- vendor has actually been paid. refunds never got that shape. refund_contribution
-- posted straight from item escrow to platform:clearing, so the moment a refund
-- was recorded the ledger said the money was settled, whether or not anybody had
-- sent it back to the backer.
--
-- that is a lie in one direction and a blind spot in the other:
--
--   when stripe issues the refund first (charge.refunded), the money is already
--   gone from the balance, and the ledger claimed we still held it.
--
--   when the app decides to refund somebody, nothing recorded that we owe them,
--   so a bucket full of closed refunds looked like money we had.
--
-- so a refund now stops at platform:refunds_pending, the mirror of
-- disbursed_pending, and settle_refund posts it to clearing once the money has
-- actually left. the end state is identical to before, which is the point: the
-- change is that the middle of the journey is visible and carries the provider's
-- reference.
-- ============================================================================
\set ON_ERROR_STOP on

-- ----------------------------------------------------------------------------
-- 1. the second step has to be recorded
-- ----------------------------------------------------------------------------
alter type public.chipin_ledger_txn_kind add value if not exists 'refund_settled';

alter table public.contributions
  add column if not exists refund_settled_at timestamptz,
  add column if not exists refund_ref text;

alter table public.contributions
  drop constraint if exists contributions_refund_settlement_coherent;
alter table public.contributions
  add constraint contributions_refund_settlement_coherent
  check ((refund_settled_at is null) = (refund_ref is null));

alter table public.contributions
  drop constraint if exists contributions_refund_settlement_refunded;
alter table public.contributions
  add constraint contributions_refund_settlement_refunded
  check (refund_settled_at is null or status = 'refunded');

alter table public.contributions
  drop constraint if exists contributions_refund_ref_len;
alter table public.contributions
  add constraint contributions_refund_ref_len
  check (refund_ref is null or char_length(btrim(refund_ref)) between 1 and 200);

comment on column public.contributions.refund_settled_at is
  'when the money actually left for the backer. null while the refund is a debt in platform:refunds_pending.';
comment on column public.contributions.refund_ref is
  'the provider reference for the refund, so the debt can be traced to the thing that paid it.';

-- ----------------------------------------------------------------------------
-- 2. a refund stops at the debt
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.refund_contribution(p_contribution_id uuid, p_reason text DEFAULT NULL::text)
 RETURNS contributions
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_c public.contributions;
  v_item public.resource_items;
  v_legs jsonb;
begin
  perform chipin.require_service_role();

  select * into v_c from public.contributions where id = p_contribution_id for update;

  if v_c.id is null then
    raise exception 'contribution not found' using errcode = 'P0002';
  end if;
  if v_c.status <> 'paid' then
    raise exception 'only paid contributions can be refunded (current: %)', v_c.status
      using errcode = '22023';
  end if;

  update public.contributions
    set status = 'refunded', refunded_at = now(), failure_code = p_reason,
        refund_settled_at = null, refund_ref = null
    where id = v_c.id
    returning * into v_c;

  v_legs := jsonb_build_array(
    jsonb_build_object('account', 'item:' || v_c.item_id::text || ':escrow',
                       'direction', 'debit',
                       'amount_minor', v_c.amount_minor),
    jsonb_build_object('account', 'platform:refunds_pending',
                       'direction', 'credit',
                       'amount_minor', v_c.total_charge_minor)
  );

  if v_c.fee_cover_minor > 0 then
    v_legs := v_legs || jsonb_build_array(
      jsonb_build_object('account', 'platform:fees',
                         'direction', 'debit',
                         'amount_minor', v_c.fee_cover_minor)
    );
  end if;

  perform chipin.post_ledger_split(
    'refund'::public.chipin_ledger_txn_kind,
    v_c.id,
    v_c.project_id,
    v_c.currency,
    coalesce(p_reason, 'refund'),
    v_legs
  );

  perform chipin.emit_event(
    'contribution.refunded', 'contribution', v_c.id,
    jsonb_build_object(
      'item_id', v_c.item_id,
      'amount_minor', v_c.amount_minor,
      'fee_cover_minor', v_c.fee_cover_minor,
      'total_charge_minor', v_c.total_charge_minor,
      'currency', v_c.currency,
      'reason', p_reason
    )
  );

  select * into v_item from public.resource_items where id = v_c.item_id for update;
  if v_item.status = 'funded' and chipin.qty_funded(v_item.id) < v_item.qty_target_scaled then
    update public.resource_items set status = 'open' where id = v_item.id;
    perform chipin.emit_event(
      'item.reopened', 'resource_item', v_item.id,
      jsonb_build_object('project_id', v_item.project_id,
                         'qty_funded_scaled', chipin.qty_funded(v_item.id),
                         'qty_target_scaled', v_item.qty_target_scaled)
    );
  end if;

  return v_c;
end;
$function$;

-- ----------------------------------------------------------------------------
-- 3. settling it
-- ----------------------------------------------------------------------------
create or replace function public.settle_refund(
  p_contribution_id uuid,
  p_ref             text
)
returns public.contributions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_c   public.contributions;
  v_ref text := nullif(btrim(p_ref), '');
begin
  perform chipin.require_service_role();

  select * into v_c from public.contributions where id = p_contribution_id for update;

  if v_c.id is null then
    raise exception 'contribution not found' using errcode = 'P0002';
  end if;

  if v_c.status <> 'refunded' then
    raise exception 'only a refunded contribution can be settled (current: %)', v_c.status
      using errcode = '22023';
  end if;

  -- a retry is a retry: the provider webhook can fire twice and the second one
  -- must not move money a second time
  if v_c.refund_settled_at is not null then
    return v_c;
  end if;

  if v_ref is null then
    raise exception 'a settled refund needs the provider reference that paid it'
      using errcode = '22023';
  end if;

  perform chipin.post_ledger(
    'refund_settled'::public.chipin_ledger_txn_kind,
    v_c.id,
    v_c.project_id,
    v_c.currency,
    'refund settled ' || v_ref,
    'platform:refunds_pending',
    'platform:clearing',
    v_c.total_charge_minor
  );

  update public.contributions
     set refund_settled_at = now(), refund_ref = v_ref
   where id = v_c.id
  returning * into v_c;

  perform chipin.emit_event(
    'contribution.refund_settled', 'contribution', v_c.id,
    jsonb_build_object(
      'item_id', v_c.item_id,
      'amount_minor', v_c.total_charge_minor,
      'currency', v_c.currency,
      'refund_ref', v_ref
    )
  );

  return v_c;
end;
$$;

revoke all on function public.settle_refund(uuid, text) from public;
grant execute on function public.settle_refund(uuid, text) to service_role;

comment on function public.settle_refund(uuid, text) is
  'posts a refunded contribution out of platform:refunds_pending once the money has actually left. idempotent, and service_role only because it is the provider that knows the money moved.';

-- ----------------------------------------------------------------------------
-- 4. what is owed, and to whom
-- ----------------------------------------------------------------------------
create or replace view public.v_refunds_pending
with (security_invoker = false) as
select
  c.id                as contribution_id,
  c.item_id,
  c.project_id,
  c.currency,
  c.total_charge_minor,
  c.refunded_at,
  c.failure_code      as reason,
  c.contributor_id,
  c.contributor_email,
  now() - c.refunded_at as owed_for
from public.contributions c
where c.status = 'refunded'
  and c.refund_settled_at is null;

comment on view public.v_refunds_pending is
  'refunds recorded but not yet paid out, one row per debt. service_role only: it carries backer identity and it is the provider that discharges it.';

revoke all on public.v_refunds_pending from anon, authenticated;
grant select on public.v_refunds_pending to service_role;
