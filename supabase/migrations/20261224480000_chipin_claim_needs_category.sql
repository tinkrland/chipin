-- ============================================================================
-- 0048. a claim needs the adapter to say it can buy this kind of thing
-- ----------------------------------------------------------------------------
-- 0045 stopped claiming at a payee with no adapter. 0046 let an adapter declare
-- the categories it can buy, and 0047 gave an item a category. this is where
-- the two meet: a claim is only handed out when the adapter serving the payee
-- has declared the item's category.
--
-- an item that does not say what it is has a null category, which matches no
-- declaration, so it is not claimed either. that is the conservative reading:
-- if nothing says what this bucket is, nothing can promise an adapter buys it.
-- items_missing_category() is the worklist for that case.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.claim_disbursements(p_worker text, p_limit integer DEFAULT 10, p_lease_seconds integer DEFAULT 300, p_max_attempts integer DEFAULT 3)
 RETURNS SETOF chipin.disbursements
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform chipin.require_service_role();

  if p_worker is null or char_length(btrim(p_worker)) < 1 then
    raise exception 'a claim needs a worker name' using errcode = '22023';
  end if;
  if p_limit is null or p_limit < 1 or p_limit > 100 then
    raise exception 'limit must be between 1 and 100' using errcode = '22023';
  end if;
  if p_lease_seconds is null or p_lease_seconds < 30 then
    raise exception 'a lease shorter than 30 seconds is not a lease' using errcode = '22023';
  end if;

  -- skip locked, so two workers draining at once take different rows instead
  -- of colliding. a live lease is invisible; an expired one is claimable again,
  -- which is how a crashed worker's work comes back without a reaper.
  -- and a payee with no adapter is not claimable at all: nobody can buy there
  -- yet, and learning that after the claim would spend an attempt on it.
  return query
  update chipin.disbursements d
     set claimed_by = btrim(p_worker),
         claimed_at = now(),
         claim_expires_at = now() + make_interval(secs => p_lease_seconds),
         attempts = d.attempts + 1
   where d.id in (
     select c.id
     from chipin.disbursements c
     where c.status = 'requested'
       and c.destination_kind = 'vendor'
       and c.attempts < p_max_attempts
       and (c.claim_expires_at is null or c.claim_expires_at < now())
       and exists (
         select 1
           from public.payees p
           join public.resource_items i on i.id = c.item_id
           join public.payee_adapter_categories ac
             on ac.payee_slug = p.slug
            and ac.category = i.category
          where p.slug = c.destination_ref
            and p.adapter_slug is not null
       )
     order by c.requested_at
     for update skip locked
     limit p_limit
   )
  returning d.*;
end;
$function$
