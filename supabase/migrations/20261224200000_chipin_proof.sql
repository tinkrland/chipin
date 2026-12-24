-- ============================================================================
-- chipin.build :: 0020 :: proof
-- ----------------------------------------------------------------------------
-- Throne's "Complete" is a self-attested receipt: the creator marks a gift as
-- received "for your own records", and it affects nothing else. That is the
-- right shape for a gift you already hold. It is the wrong shape here, because
-- the money is restricted and the restriction has to be auditable.
--
-- So proof splits by route:
--
--   vendor_direct  -> CORROBORATION. We paid the vendor, so the transfer is
--                     already the evidence. Proof is a receipt for the builder
--                     and the backers, and cannot be a gate, because the money
--                     has already left.
--   reimbursement  -> PRECONDITION. Without a receipt it is just cash with
--                     extra steps, which is the thing this product refuses.
--
-- Fulfilment therefore needs proof, and only a funded bucket can be fulfilled.
-- ============================================================================

do $$ begin
  create type public.chipin_proof_kind as enum ('receipt', 'screenshot', 'url', 'note');
exception when duplicate_object then null; end $$;

alter type public.chipin_item_status add value if not exists 'fulfilled';

create table if not exists chipin.item_proofs (
  id            uuid primary key default gen_random_uuid(),
  item_id       uuid not null references public.resource_items (id) on delete cascade,
  kind          public.chipin_proof_kind not null default 'receipt',
  url           text,
  note          text,
  amount_minor  bigint,
  submitted_by  uuid references public.profiles (id) on delete set null,
  created_at    timestamptz not null default now(),

  -- a proof with neither a link nor a sentence is not a proof
  constraint item_proofs_has_content
    check (url is not null or (note is not null and btrim(note) <> '')),
  -- https only: an http receipt link is a downgrade waiting to happen
  constraint item_proofs_url_shape
    check (url is null or url ~ '^https://[^[:space:]]+$'),
  constraint item_proofs_url_len
    check (url is null or char_length(url) <= 500),
  constraint item_proofs_note_len
    check (note is null or char_length(note) <= 500),
  constraint item_proofs_amount_valid
    check (amount_minor is null or amount_minor > 0)
);

create index if not exists item_proofs_item_idx
  on chipin.item_proofs (item_id, created_at desc);

-- Append-only. A proof is a claim about what happened, so it is history: you
-- add another one to correct it, you do not quietly rewrite the old one.
create or replace function chipin.forbid_proof_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'proofs are append-only (proof %)', old.id
    using errcode = '23514';
end;
$$;

drop trigger if exists item_proofs_append_only on chipin.item_proofs;
create trigger item_proofs_append_only
  before update on chipin.item_proofs
  for each row execute function chipin.forbid_proof_mutation();

-- ------------------------------------------------------------- fulfilment ---
create or replace function chipin.guard_item_fulfilment()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  -- fulfilled is terminal: the money is spent, so a later refund cannot quietly
  -- reopen a bucket whose funds have already gone to a vendor
  if old.status = 'fulfilled' and new.status <> 'fulfilled' then
    raise exception 'a fulfilled bucket cannot be reopened (item %)', old.id
      using errcode = '23514';
  end if;

  if new.status = 'fulfilled' and old.status <> 'fulfilled' then
    if old.status <> 'funded' then
      raise exception 'only a funded bucket can be fulfilled (item % is %)', old.id, old.status
        using errcode = '23514';
    end if;

    if not exists (select 1 from chipin.item_proofs p where p.item_id = old.id) then
      raise exception 'fulfilment needs proof: attach a receipt before marking item % spent', old.id
        using errcode = '23514';
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists resource_items_fulfilment_guard on public.resource_items;
create trigger resource_items_fulfilment_guard
  before update on public.resource_items
  for each row execute function chipin.guard_item_fulfilment();

-- ------------------------------------------------------------------ RPCs ----
-- Owner-only. The proof is the builder's claim, so only the builder may make it.
create or replace function public.add_item_proof(
  p_item_id uuid,
  p_kind public.chipin_proof_kind default 'receipt',
  p_url text default null,
  p_note text default null,
  p_amount_minor bigint default null
)
returns chipin.item_proofs
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_owner uuid;
  v_row chipin.item_proofs;
begin
  if v_uid is null then
    raise exception 'sign in to attach proof' using errcode = '42501';
  end if;

  select p.owner_id into v_owner
  from public.resource_items i
  join public.projects p on p.id = i.project_id
  where i.id = p_item_id;

  if v_owner is null then
    raise exception 'resource item not found' using errcode = 'P0002';
  end if;

  if v_owner <> v_uid then
    raise exception 'only the project owner can attach proof' using errcode = '42501';
  end if;

  insert into chipin.item_proofs (item_id, kind, url, note, amount_minor, submitted_by)
  values (p_item_id, coalesce(p_kind, 'receipt'), nullif(btrim(p_url), ''),
          nullif(btrim(p_note), ''), p_amount_minor, v_uid)
  returning * into v_row;

  return v_row;
end;
$$;

-- Marks the bucket spent. The trigger above decides whether that is allowed, so
-- this function never re-implements the rule.
create or replace function public.fulfil_item(p_item_id uuid)
returns public.resource_items
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_owner uuid;
  v_row public.resource_items;
begin
  if v_uid is null then
    raise exception 'sign in to fulfil a bucket' using errcode = '42501';
  end if;

  select p.owner_id into v_owner
  from public.resource_items i
  join public.projects p on p.id = i.project_id
  where i.id = p_item_id
  for update of i;

  if v_owner is null then
    raise exception 'resource item not found' using errcode = 'P0002';
  end if;

  if v_owner <> v_uid then
    raise exception 'only the project owner can fulfil a bucket' using errcode = '42501';
  end if;

  update public.resource_items
     set status = 'fulfilled'
   where id = p_item_id
  returning * into v_row;

  perform chipin.emit_event(
    'item.fulfilled',
    'item',
    p_item_id,
    jsonb_build_object('project_id', v_row.project_id)
  );

  return v_row;
end;
$$;

-- ------------------------------------------------------------------ RLS -----
alter table chipin.item_proofs enable row level security;

drop policy if exists item_proofs_read on chipin.item_proofs;
create policy item_proofs_read on chipin.item_proofs
  for select
  using (
    exists (
      select 1
      from public.resource_items i
      join public.projects p on p.id = i.project_id
      where i.id = item_proofs.item_id
        and (p.status <> 'draft' or p.owner_id = auth.uid())
    )
  );

-- no insert/update/delete policies: writes go through the RPCs above, so the
-- owner check and the append-only rule cannot be bypassed from the client

revoke all on chipin.item_proofs from anon, authenticated;
grant select on chipin.item_proofs to anon, authenticated;

-- the public projection: what a backer can see of the loop being closed
create or replace view public.v_item_proofs
with (security_invoker = false) as
select
  p.item_id,
  i.project_id,
  pj.slug       as project_slug,
  p.kind,
  p.url,
  p.note,
  p.amount_minor,
  p.created_at
from chipin.item_proofs p
join public.resource_items i on i.id = p.item_id
join public.projects pj on pj.id = i.project_id
where pj.status <> 'draft';

grant select on public.v_item_proofs to anon, authenticated;

revoke all on function public.add_item_proof(uuid, public.chipin_proof_kind, text, text, bigint)
  from public, anon, authenticated;
grant execute on function public.add_item_proof(uuid, public.chipin_proof_kind, text, text, bigint)
  to authenticated;

revoke all on function public.fulfil_item(uuid) from public, anon, authenticated;
grant execute on function public.fulfil_item(uuid) to authenticated;

revoke all on function chipin.forbid_proof_mutation() from public, anon, authenticated;
revoke all on function chipin.guard_item_fulfilment() from public, anon, authenticated;
