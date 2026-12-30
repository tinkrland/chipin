-- ============================================================================
-- 0040. a refund can be asked for
-- ----------------------------------------------------------------------------
-- refund_contribution is service_role only, which means the only way to refund
-- a backer today is the stripe dashboard. that works, and the webhook records
-- it, but it puts the one money-out decision that a builder will actually want
-- behind a second product's ui, and it means an owner cannot give money back
-- without holding a stripe key.
--
-- so the body moves into chipin.refund_core, which is not reachable by a client
-- (chipin schema, revoked, no grant), and two doors keep their own gates:
--
--   public.refund_contribution   service_role, unchanged behaviour
--   public.request_refund        the backer who paid, or the owner of the chipin
--
-- the flag-based shortcut was considered and rejected: set_config is callable by
-- anyone, so a session flag that stands in for a permission is a permission
-- anyone can grant themselves.
--
-- the money rules are the same for both doors and are about whether the money is
-- still there, not about who is asking:
--
--   the item's escrow must cover the contribution, so money already spent is not
--   refundable, and a fulfilled bucket has nothing left to give back
--   no disbursement may be in flight, because that money is promised to a vendor
--   even though it is still on the books
--
-- a refund is a debt the moment it is recorded (0033) and the executor (0034)
-- pays it, so this function does not talk to a provider at all.
-- ============================================================================

create or replace function chipin.refund_core(p_contribution_id uuid, p_reason text default null)
 RETURNS contributions
 LANGUAGE plpgsql
 SECURITY DEFINER
 set search_path = ''
AS $function$
declare
  v_c public.contributions;
  v_item public.resource_items;
  v_legs jsonb;
begin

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

revoke all on function chipin.refund_core(uuid, text) from public;
revoke all on function chipin.refund_core(uuid, text) from anon, authenticated;

comment on function chipin.refund_core(uuid, text) is
  'the refund legs, with no caller check. reachable only from the two public doors.';

-- ----------------------------------------------------- the operator door -----
create or replace function public.refund_contribution(
  p_contribution_id uuid,
  p_reason          text default null
) returns public.contributions
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform chipin.require_service_role();
  return chipin.refund_core(p_contribution_id, p_reason);
end;
$$;

revoke all on function public.refund_contribution(uuid, text) from public;
revoke all on function public.refund_contribution(uuid, text) from anon, authenticated;
grant execute on function public.refund_contribution(uuid, text) to service_role;

-- ------------------------------------------------------- the owner door -----
create or replace function public.request_refund(
  p_contribution_id uuid,
  p_reason          text default null
) returns public.contributions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_c      public.contributions;
  v_item   public.resource_items;
  v_uid    uuid := auth.uid();
  v_owner  boolean;
  v_backer boolean;
  v_escrow bigint;
begin
  if v_uid is null then
    raise exception 'sign in to ask for a refund' using errcode = '28000';
  end if;

  select * into v_c from public.contributions where id = p_contribution_id;
  if v_c.id is null then
    raise exception 'contribution not found' using errcode = 'P0002';
  end if;

  -- lock the bucket first and the contribution second, which is the order the
  -- capture path uses, so the two cannot deadlock against each other
  select * into v_item from public.resource_items where id = v_c.item_id for update;
  select * into v_c from public.contributions where id = p_contribution_id for update;

  select exists (select 1 from public.projects p
                  where p.id = v_c.project_id and p.owner_id = v_uid)
    into v_owner;
  v_backer := (v_c.contributor_id = v_uid);

  if not (v_owner or v_backer) then
    raise exception 'only the backer who paid or the owner of this chipin can ask for this refund'
      using errcode = '42501';
  end if;

  if v_c.status <> 'paid' then
    raise exception 'only a paid contribution can be refunded (current: %)', v_c.status
      using errcode = '22023';
  end if;

  -- money already promised to a vendor is not on the table, even though it is
  -- still on the books as disbursed_pending
  if exists (select 1 from chipin.disbursements d
              where d.item_id = v_c.item_id and d.status = 'requested') then
    raise exception 'this bucket has a purchase in flight, so its money is already promised'
      using errcode = '23514';
  end if;

  v_escrow := chipin.item_escrow_minor(v_c.item_id);
  if v_escrow < v_c.amount_minor then
    raise exception 'this bucket has already spent the money: it holds % but this refund needs %',
      chipin.format_money(v_escrow, v_c.currency), chipin.format_money(v_c.amount_minor, v_c.currency)
      using errcode = '23514';
  end if;

  return chipin.refund_core(p_contribution_id, p_reason);
end;
$$;

revoke all on function public.request_refund(uuid, text) from public;
grant execute on function public.request_refund(uuid, text) to authenticated;

comment on function public.request_refund(uuid, text) is
  'a backer or the owner records a refund. it becomes a debt (0033) and refund-execute pays it.';
