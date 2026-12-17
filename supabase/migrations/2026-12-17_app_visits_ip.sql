-- App visits count new visitors by internet address too (2026-12-17, the owner's ask:
-- "new visits must be a new ip each time, if a phone that have visited before must not
-- add to new visit again"). The same phone has a separate device id in Safari, the
-- Home Screen app and WhatsApp's browser, so each looked new. Each row now keeps a
-- one-way hash of the visitor's IP address (never the address itself). A visitor is
-- new only if neither their device id nor their IP hash was seen on an earlier day,
-- and Visitors / New visitors count one per IP (or per device for old rows without one).
alter table public.app_visits add column if not exists ip_hash text;
create index if not exists app_visits_ip on public.app_visits (ip_hash, day);

create or replace function public.app_visit_ip_hash()
returns text language plpgsql stable security definer set search_path = public as $$
declare h json; ip text;
begin
  begin h := current_setting('request.headers', true)::json; exception when others then return null; end;
  if h is null then return null; end if;
  ip := coalesce(nullif(h->>'cf-connecting-ip',''), nullif(h->>'x-real-ip',''),
                 nullif(trim(split_part(coalesce(h->>'x-forwarded-for',''), ',', 1)),''));
  if ip is null then return null; end if;
  return encode(sha256(convert_to('vf-visits:' || ip, 'UTF8')), 'hex');
end $$;
revoke all on function public.app_visit_ip_hash() from public, anon, authenticated;

create or replace function public.log_app_visit(p_device text, p_platform text, p_installed boolean)
returns void language plpgsql security definer set search_path = public as $$
declare d date := (now() at time zone 'Indian/Maldives')::date;
        u text := public.app_uid();
        ih text := public.app_visit_ip_hash();
begin
  if p_device is null or p_device !~ '^[a-z0-9]{12,40}$' then return; end if;
  if exists (select 1 from public.app_visit_ignored_devices where device = p_device) then return; end if;
  if public.app_visit_skip_uid(u) then
    insert into public.app_visit_ignored_devices (device) values (p_device) on conflict do nothing;
    delete from public.app_visits where device = p_device;
    return;
  end if;
  if p_platform not in ('phone','tablet','pc') then p_platform := 'phone'; end if;
  insert into public.app_visits as v (day, device, uid, platform, installed, ip_hash)
  values (d, p_device, u, p_platform, coalesce(p_installed,false), ih)
  on conflict (day, device) do update
    set hits = least(v.hits + 1, 1000), last_at = now(),
        uid = coalesce(excluded.uid, v.uid),
        installed = v.installed or excluded.installed,
        platform = excluded.platform,
        ip_hash = coalesce(v.ip_hash, excluded.ip_hash);
end $$;
revoke all on function public.log_app_visit(text,text,boolean) from public;
grant execute on function public.log_app_visit(text,text,boolean) to anon, authenticated;

create or replace function public.admin_app_stats(p_days int default 30)
returns json language plpgsql security definer set search_path = public as $$
declare
  n int := greatest(1, least(coalesce(p_days,30), 365));
  today date := (now() at time zone 'Indian/Maldives')::date;
  d0 date := today - (n - 1);
  res json;
begin
  if not public.is_admin() then raise exception 'not_admin'; end if;
  with v as (select *, coalesce(ip_hash, 'dev:' || device) as who from public.app_visits),
  -- a row is new when neither its device nor its IP was seen on an earlier day
  flag as (
    select v.*, (not exists (select 1 from public.app_visits w where w.device = v.device and w.day < v.day)
             and (v.ip_hash is null or not exists (select 1 from public.app_visits w where w.ip_hash = v.ip_hash and w.day < v.day))) as is_new
    from v),
  days as (select generate_series(d0, today, interval '1 day')::date as day),
  per as (
    select day, count(distinct who) visitors, sum(hits) visits,
           count(distinct who) filter (where uid is not null) signed_in,
           count(distinct who) filter (where is_new) new_visitors
    from flag where day between d0 and today group by day),
  acc as (select (created_at at time zone 'Indian/Maldives')::date as day, count(*) as n
          from public.user_profiles where created_at >= d0 group by 1)
  select json_build_object(
    'days', n, 'from', d0, 'to', today,
    'daily', (select json_agg(json_build_object(
        'day', days.day, 'visitors', coalesce(per.visitors,0), 'visits', coalesce(per.visits,0),
        'signed_in', coalesce(per.signed_in,0), 'new', coalesce(per.new_visitors,0),
        'accounts', coalesce(acc.n,0)) order by days.day)
      from days left join per using (day) left join acc using (day)),
    'unique_visitors', (select count(distinct who) from v where day between d0 and today),
    'unique_people', (select count(distinct uid) from v where day between d0 and today and uid is not null),
    'visits', (select coalesce(sum(hits),0) from v where day between d0 and today),
    'new_visitors', (select count(distinct who) from flag where is_new and day between d0 and today),
    'new_accounts', (select count(*) from public.user_profiles where created_at >= d0),
    'phone', (select count(distinct device) from v where day between d0 and today and platform='phone'),
    'tablet', (select count(distinct device) from v where day between d0 and today and platform='tablet'),
    'pc', (select count(distinct device) from v where day between d0 and today and platform='pc'),
    'installed', (select count(distinct device) from v where day between d0 and today and installed),
    'today', (select count(distinct who) from v where day = today),
    'since', (select min(day) from public.app_visits)
  ) into res;
  return res;
end $$;
revoke all on function public.admin_app_stats(int) from public;
grant execute on function public.admin_app_stats(int) to anon, authenticated;
