-- ============================================================================
-- 0045. a payee nobody can buy from is not claimed
-- ----------------------------------------------------------------------------
-- 0044 put adapter_ready on the queue beside the plan. the worker still
-- claimed every requested vendor row and found out there was no adapter
-- afterwards, then released it with payee_adapter_missing. release is not
-- neutral: the claim already incremented attempts, so three passes over the
-- same row exhaust it and it starts to look like a bucket that needs a human.
-- a payee with no adapter is our gap, not a failed purchase, and it must not
-- cost the request its attempts.
--
-- so the claim reads the same fact the queue shows. a payee with no adapter is
-- not claimed at all: the request stays open and visible in the queue with
-- adapter_ready false, and becomes claimable the moment an adapter is named.
-- ============================================================================

create or replace function public.claim_disbursements(
  p_worker        text,
  p_limit         integer default 10,
  p_lease_seconds integer default 300,
  p_max_attempts  integer default 3
) returns setof chipin.disbursements
language plpgsql
security definer
set search_path = ''
as $$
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
          where p.slug = c.destination_ref
            and p.adapter_slug is not null
       )
     order by c.requested_at
     for update skip locked
     limit p_limit
   )
  returning d.*;
end;
$$;

revoke all on function public.claim_disbursements(text, integer, integer, integer) from public;
grant execute on function public.claim_disbursements(text, integer, integer, integer) to service_role;
