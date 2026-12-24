-- ============================================================================
-- chipin.build :: 0023 :: close the anon-key bypass
-- ----------------------------------------------------------------------------
-- Until now, public.start_contribution was granted to anon, so anyone holding
-- the publishable key could create pending contributions directly against
-- PostgREST. That walks straight past the edge guard in 0017, which is the only
-- place a captcha or an address limit can exist, because the database cannot
-- see an IP.
--
-- The guard was therefore protecting a door next to an open window.
--
-- The split below is the principled one, not just a revoke:
--
--   signed in   -> the database knows who you are, so the identity limits in
--                  0011 are the real control (2 open quotes per item, 60 per
--                  hour). No IP needed; start_contribution still works.
--   anonymous   -> identity is an email the caller chooses, so it can be
--                  rotated at will. Identity limits bind nothing. This path
--                  MUST pass the edge, where the captcha and the address
--                  budget live, and it arrives as start_contribution_for with
--                  a verified actor of null.
--
-- Both entry points delegate to one body, chipin.create_contribution, which
-- takes the actor as a parameter instead of reading auth.uid() from an ambient
-- JWT. The actor is then explicit at every call site, which is what makes the
-- service-role entry point safe to reason about.
-- ============================================================================

create or replace function chipin.create_contribution(
  p_actor uuid,
  p_item_id uuid,
  p_qty_scaled bigint,
  p_idempotency_key text,
  p_message text default null,
  p_is_anonymous boolean default false,
  p_contributor_email text default null,
  p_cover_fees boolean default false
)
returns public.contributions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := p_actor;
  v_email text := lower(nullif(btrim(p_contributor_email), ''));
  v_scope text;
  v_existing public.contributions;
  v_row public.contributions;
  v_item record;
  v_settings chipin.settings;
  v_funded bigint;
  v_reserved bigint;
  v_available bigint;
  v_open_quotes integer;
  v_used integer;
  v_amount bigint;
  v_cover integer := 0;
begin
  if p_idempotency_key is null or char_length(p_idempotency_key) < 8 then
    raise exception 'idempotency_key must be at least 8 characters' using errcode = '22023';
  end if;
  if p_qty_scaled is null or p_qty_scaled <= 0 then
    raise exception 'qty_scaled must be a positive integer' using errcode = '22023';
  end if;

  if v_uid is not null and not exists (select 1 from public.profiles where id = v_uid) then
    raise exception 'create a profile before contributing' using errcode = '42501';
  end if;

  v_scope := coalesce(v_uid::text, v_email);
  if v_scope is null then
    raise exception 'a signed-in user or an email is required' using errcode = '22023';
  end if;

  -- Idempotent replay: same key, same contributor, same row. Checked before
  -- any limit, so a retry of a request that already succeeded is never
  -- penalised for being retried.
  select * into v_existing
  from public.contributions
  where contributor_scope = v_scope
    and idempotency_key = p_idempotency_key;
  if v_existing.id is not null then
    return v_existing;
  end if;

  select * into v_settings from chipin.settings where id;

  -- Serialize on the item row so two simultaneous backers cannot both take
  -- the last remaining units. Every read below happens after this lock, so it
  -- sees the other transaction's committed pending row.
  select i.*,
         p.status         as project_status,
         p.currency       as project_currency,
         p.owner_id       as project_owner_id,
         p.allow_overflow as project_allow_overflow
    into v_item
  from public.resource_items i
  join public.projects p on p.id = i.project_id
  where i.id = p_item_id
  for update of i;

  if v_item.id is null then
    raise exception 'resource item not found' using errcode = 'P0002';
  end if;

  if v_item.project_status = 'draft'
     and (v_uid is null or v_uid <> v_item.project_owner_id) then
    raise exception 'project is not published' using errcode = '42501';
  end if;

  if v_item.project_status not in ('live', 'paused') then
    raise exception 'project is % and is not accepting contributions', v_item.project_status
      using errcode = '22023';
  end if;

  if v_item.status <> 'open' then
    raise exception 'item is % and is not accepting contributions', v_item.status
      using errcode = '22023';
  end if;

  -- Capacity is funded + already reserved, not just funded.
  v_funded    := chipin.qty_funded(p_item_id);
  v_reserved  := chipin.qty_reserved(p_item_id);
  v_available := greatest(0, v_item.qty_target_scaled - v_funded - v_reserved);

  if p_qty_scaled > v_available and not v_item.project_allow_overflow then
    raise exception 'only % of % remaining on this item (% funded, % held by other checkouts)',
      v_available, v_item.qty_target_scaled, v_funded, v_reserved
      using errcode = '22023';
  end if;

  v_amount := greatest(1, chipin.quote_minor(v_item.unit_price_minor, p_qty_scaled, v_item.unit_scale));

  -- The floor protects the net, not the gross: a fee cover must not be a way
  -- to sneak a sub-minimum contribution through.
  if v_amount < v_settings.min_checkout_minor then
    raise exception 'the minimum contribution is % % (this quote is % %)',
      v_settings.min_checkout_minor, v_item.project_currency,
      v_amount, v_item.project_currency
      using errcode = '22023';
  end if;

  -- ------------------------------------------------ abuse limits, last
  -- Placed after every other check so a caller is only charged for attempts
  -- that were otherwise valid.

  select count(*) into v_open_quotes
  from public.contributions c
  where c.item_id = p_item_id
    and c.contributor_scope = v_scope
    and c.status = 'pending';

  if v_open_quotes >= v_settings.max_open_quotes_per_item then
    raise exception 'too many open checkouts on this item (% of %); finish or abandon one first',
      v_open_quotes, v_settings.max_open_quotes_per_item
      using errcode = '53400';
  end if;

  v_used := chipin.consume_rate_limit(
    v_scope, 'start_contribution', v_settings.max_quotes_per_hour, 3600
  );

  if v_used = 0 then
    raise exception 'too many contribution attempts this hour (limit %); try again later',
      v_settings.max_quotes_per_hour
      using errcode = '53400';
  end if;

  -- ---------------------------------------------------------------- quote
  if coalesce(p_cover_fees, false) and v_settings.fee_cover_enabled then
    v_cover := chipin.fee_cover_minor(v_amount)::integer;
  end if;

  insert into public.contributions (
    project_id, item_id, contributor_id, contributor_email, is_anonymous,
    qty_scaled, amount_minor, fee_cover_minor, currency, status, idempotency_key,
    quote_expires_at, message
  ) values (
    v_item.project_id, p_item_id, v_uid, v_email, coalesce(p_is_anonymous, false),
    p_qty_scaled, v_amount, v_cover, v_item.project_currency, 'pending', p_idempotency_key,
    now() + interval '30 minutes', nullif(btrim(p_message), '')
  )
  returning * into v_row;

  perform chipin.emit_event(
    'contribution.pending',
    'contribution',
    v_row.id,
    jsonb_build_object(
      'item_id', v_row.item_id,
      'project_id', v_row.project_id,
      'qty_scaled', v_row.qty_scaled,
      'amount_minor', v_row.amount_minor,
      'fee_cover_minor', v_row.fee_cover_minor,
      'total_charge_minor', v_row.total_charge_minor,
      'currency', v_row.currency
    )
  );

  return v_row;
end;
$$;
-- ----------------------------------------------------------------------------
-- Entry point 1: signed in.
--
-- Same signature as before so existing callers keep working, but it now
-- refuses an anonymous actor in the body rather than relying only on the grant.
-- A grant can be re-added by a later migration or a careless `grant all`; this
-- check cannot, and it is the actual security boundary.
-- ----------------------------------------------------------------------------
create or replace function public.start_contribution(
  p_item_id uuid,
  p_qty_scaled bigint,
  p_idempotency_key text,
  p_message text default null,
  p_is_anonymous boolean default false,
  p_contributor_email text default null,
  p_cover_fees boolean default false
)
returns public.contributions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := auth.uid();
begin
  if v_actor is null then
    raise exception 'anonymous contributions must go through the contribution gateway'
      using errcode = '42501';
  end if;

  return chipin.create_contribution(
    v_actor, p_item_id, p_qty_scaled, p_idempotency_key,
    p_message, p_is_anonymous, p_contributor_email, p_cover_fees
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- Entry point 2: the gateway.
--
-- Service role only, because the caller supplies the actor. That is safe
-- precisely because only the edge function holds the service key, and it
-- derives p_actor from a JWT the platform verified rather than from the body.
--
-- A null actor here is the guest path: captcha and address budget have already
-- run, and an email is still required downstream.
-- ----------------------------------------------------------------------------
create or replace function public.start_contribution_for(
  p_actor uuid,
  p_item_id uuid,
  p_qty_scaled bigint,
  p_idempotency_key text,
  p_message text default null,
  p_is_anonymous boolean default false,
  p_contributor_email text default null,
  p_cover_fees boolean default false
)
returns public.contributions
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform chipin.require_service_role();

  return chipin.create_contribution(
    p_actor, p_item_id, p_qty_scaled, p_idempotency_key,
    p_message, p_is_anonymous, p_contributor_email, p_cover_fees
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- The grants that close the window.
-- ----------------------------------------------------------------------------
revoke all on function public.start_contribution(
  uuid, bigint, text, text, boolean, text, boolean) from public, anon;

grant execute on function public.start_contribution(
  uuid, bigint, text, text, boolean, text, boolean) to authenticated, service_role;

revoke all on function public.start_contribution_for(
  uuid, uuid, bigint, text, text, boolean, text, boolean) from public, anon, authenticated;

grant execute on function public.start_contribution_for(
  uuid, uuid, bigint, text, text, boolean, text, boolean) to service_role;
