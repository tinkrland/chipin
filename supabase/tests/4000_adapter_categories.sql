-- ============================================================================
-- 4000. an adapter says which categories it can buy
-- ============================================================================
do $$
declare
  v_err text;
  v_n   integer;
begin
  -- 3800 leaves gmicloud adapted, so start from the state this suite is about
  update public.payees set adapter_slug = null where slug = 'gmicloud';

  -- a payee with no adapter cannot declare anything
  begin
    insert into public.payee_adapter_categories (payee_slug, category)
    values ('gmicloud', 'compute');
    raise exception 'expected a declaration without an adapter to be refused';
  exception when sqlstate '23514' then
    v_err := sqlerrm;
  end;
  if v_err not like '%no adapter cannot declare%' then
    raise exception 'unexpected error: %', v_err;
  end if;

  update public.payees set adapter_slug = 'gmicloud-issuing' where slug = 'gmicloud';

  insert into public.payee_adapter_categories (payee_slug, category)
  values ('gmicloud', 'compute'), ('gmicloud', 'api');

  -- who can buy compute is now a question with an answer
  if not exists (select 1 from public.payees_serving_category('compute') s
                  where s.payee_slug = 'gmicloud' and s.adapter_slug = 'gmicloud-issuing') then
    raise exception 'gmicloud declares compute and must appear for it';
  end if;

  -- and declaring compute is not declaring everything
  if exists (select 1 from public.payees_serving_category('domain') s where s.payee_slug = 'gmicloud') then
    raise exception 'gmicloud never declared domain';
  end if;

  -- a category is declared once
  begin
    insert into public.payee_adapter_categories (payee_slug, category) values ('gmicloud', 'compute');
    raise exception 'expected a duplicate declaration to be refused';
  exception when unique_violation then
    null;
  end;

  -- the enum is the list, so a made up category cannot be stored
  begin
    insert into public.payee_adapter_categories (payee_slug, category)
    values ('gmicloud', 'quantum'::public.chipin_preset_category);
    raise exception 'expected an unknown category to be refused';
  exception when invalid_text_representation then
    null;
  end;

  -- taking the adapter away takes its declarations with it
  update public.payees set adapter_slug = null where slug = 'gmicloud';

  select count(*) into v_n from public.payee_adapter_categories where payee_slug = 'gmicloud';
  if v_n <> 0 then
    raise exception 'declarations outlived the adapter, % left', v_n;
  end if;
  if exists (select 1 from public.payees_serving_category('compute') s where s.payee_slug = 'gmicloud') then
    raise exception 'a payee with no adapter cannot still serve compute';
  end if;

  raise notice 'adapter categories: all assertions passed';
end $$;
