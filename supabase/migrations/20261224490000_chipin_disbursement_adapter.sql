-- ============================================================================
-- 0049. the worker asks who can buy for this payee
-- ----------------------------------------------------------------------------
-- the registry in purchase-execute has been keyed by payee slug, and the claim
-- returns a disbursement row that carries no adapter. a payee that named an
-- adapter in 0043 is what the claim reads now, so the worker needs the same
-- fact by the same name, or the two disagree about who buys.
--
-- one lookup, by disbursement, returning the adapter the payee declared. null
-- means the payee names none (which the claim already refuses) or the row is
-- not a vendor purchase.
-- ============================================================================

create or replace function public.disbursement_adapter(p_disbursement uuid)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select pay.adapter_slug
    from chipin.disbursements d
    join public.payees pay
      on pay.slug = d.destination_ref
     and d.destination_kind = 'vendor'
   where d.id = p_disbursement;
$$;

revoke all on function public.disbursement_adapter(uuid) from public;
revoke all on function public.disbursement_adapter(uuid) from anon, authenticated;
grant execute on function public.disbursement_adapter(uuid) to service_role;
