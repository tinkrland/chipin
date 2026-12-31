-- ============================================================================
-- 3700. a vendor we cannot pay is a worklist item, not a silence
-- ============================================================================
do $$
declare
  v_rows    integer;
  v_offers  bigint;
  v_adapter text;
  v_err     text;
begin
  -- nobody has written an adapter yet, so every seeded payee starts as a gap
  if exists (select 1 from public.payees where adapter_slug is not null) then
    raise exception 'the fixture must start with no adapters';
  end if;

  -- a payee with no price rows is not something an adapter could buy, so it must
  -- not appear. the fixture has to contain one, or the join is untested.
  insert into public.payees (slug, display_name, payee_kind)
  values ('unpriced-vendor', 'Unpriced Vendor', 'cloud')
  on conflict (slug) do nothing;

  if exists (select 1 from public.payees_without_adapter() w where w.payee_slug = 'unpriced-vendor') then
    raise exception 'a payee with no price rows must not reach the worklist';
  end if;

  -- the worklist is payees we have priced, not every payee row
  select count(*) into v_rows from public.payees_without_adapter();
  if v_rows = 0 then
    raise exception 'a seeded payee with offers must appear on the worklist';
  end if;

  if exists (
    select 1 from public.payees_without_adapter() w
     where not exists (select 1 from public.payee_offers o where o.payee_slug = w.payee_slug)
  ) then
    raise exception 'a payee with no prices is not a worklist item';
  end if;

  -- the count is the reason it is ranked, so it has to be real
  select offer_count into v_offers
    from public.payees_without_adapter() w
   where w.payee_slug = 'porkbun';
  if v_offers is null or v_offers < 1 then
    raise exception 'porkbun is priced and must carry its offer count, got %', v_offers;
  end if;

  -- writing an adapter is the only thing that takes a vendor off the list
  update public.payees set adapter_slug = 'stripe-issuing' where slug = 'porkbun';

  if exists (select 1 from public.payees_without_adapter() w where w.payee_slug = 'porkbun') then
    raise exception 'a payee with an adapter must leave the worklist';
  end if;

  select adapter_slug into v_adapter
    from public.v_payee_adapters where payee_slug = 'porkbun';
  if v_adapter is distinct from 'stripe-issuing' then
    raise exception 'the view must show the adapter, got %', v_adapter;
  end if;

  if not (select has_adapter from public.v_payee_adapters where payee_slug = 'porkbun') then
    raise exception 'has_adapter must follow the column';
  end if;

  -- and the shape is enforced, because a slug is what the worker matches on
  begin
    update public.payees set adapter_slug = 'Stripe Issuing' where slug = 'gmicloud';
    raise exception 'expected a malformed adapter slug to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  if v_err not like '%payees_adapter_slug_format%' then
    raise exception 'unexpected error: %', v_err;
  end if;

  update public.payees set adapter_slug = null where slug = 'porkbun';

  raise notice 'payee adapters: all assertions passed';
end $$;
