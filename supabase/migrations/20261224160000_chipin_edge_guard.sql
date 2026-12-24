-- ============================================================================
-- chipin.build :: 0017 :: the edge guard
-- ----------------------------------------------------------------------------
-- Identity limits live in 0011. They cannot see an IP, and an IP is the only
-- handle a guest has before they type an email. So the IP counter is the same
-- race-free machinery with a different scope prefix, and the decision to call
-- it belongs at the edge, where the address is actually visible.
-- ============================================================================

alter table chipin.settings
  add column if not exists max_checkout_sessions_per_ip_hour integer not null default 20;

alter table chipin.settings
  drop constraint if exists settings_max_ip_valid;
alter table chipin.settings
  add constraint settings_max_ip_valid check (max_checkout_sessions_per_ip_hour >= 0);

comment on column chipin.settings.max_checkout_sessions_per_ip_hour is
  'Ceiling on checkout sessions created from one address per hour. 20 is generous for a shared NAT and tight for a script.';

-- ---------------------------------------------------------------------------
-- The public door to the counter.
--
-- The address is validated before it is used as a scope key: a scope is a text
-- primary key column, and an unvalidated client-supplied string there is a way
-- to write unbounded rows with attacker-chosen content. Anything that is not
-- address-shaped is refused rather than stored.
-- ---------------------------------------------------------------------------
create or replace function public.consume_ip_limit(
  p_ip text,
  p_action text,
  p_max integer default null,
  p_window_seconds integer default 3600
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ip text := btrim(coalesce(p_ip, ''));
  v_max integer;
begin
  perform chipin.require_service_role();

  if v_ip = '' then
    raise exception 'a client ip is required' using errcode = '22023';
  end if;
  if char_length(v_ip) > 45 then
    raise exception 'client ip is too long to be an address' using errcode = '22023';
  end if;
  -- hex, dots and colons only: enough for IPv4, IPv6 and IPv4-mapped IPv6.
  if v_ip !~ '^[0-9a-fA-F:.]+$' then
    raise exception 'malformed client ip' using errcode = '22023';
  end if;
  if p_action is null or btrim(p_action) = '' then
    raise exception 'an action is required' using errcode = '22023';
  end if;

  v_max := coalesce(
    p_max,
    (select s.max_checkout_sessions_per_ip_hour from chipin.settings s where s.id)
  );

  -- 0 means denied; a successful consumption is never 0.
  return chipin.consume_rate_limit('ip:' || v_ip, p_action, v_max, p_window_seconds);
end;
$$;

revoke all on function public.consume_ip_limit(text, text, integer, integer)
  from public, anon, authenticated;
grant execute on function public.consume_ip_limit(text, text, integer, integer)
  to service_role;

comment on function public.consume_ip_limit(text, text, integer, integer) is
  'Counts one attempt against an address. Returns 0 when over the limit, otherwise the new count.';
