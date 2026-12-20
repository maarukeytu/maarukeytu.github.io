-- App visits → New visitors: the time of the first visit and the last time seen
-- (2026-12-20, the owner's ask: "Give the visit time"). Same function as
-- 2026-12-20_admin_visitor_people.sql, now also returning first_at / last_at and listed
-- newest first by time. Apply after that migration.

create or replace function public.admin_new_visitors(p_days int default 30)
returns json language plpgsql security definer set search_path = public as $$
declare
  n int := greatest(1, least(coalesce(p_days,30), 365));
  today date := (now() at time zone 'Indian/Maldives')::date;
  d0 date := today - (n - 1);
  res json;
begin
  if not public.is_admin() then raise exception 'not_admin'; end if;
  with v as (select *, coalesce(ip_hash, 'dev:' || device) as who from public.app_visits),
  flag as (
    select v.* from v
    where v.day between d0 and today
      and not exists (select 1 from public.app_visits w where w.device = v.device and w.day < v.day)
      and (v.ip_hash is null or not exists (select 1 from public.app_visits w where w.ip_hash = v.ip_hash and w.day < v.day))),
  firsts as (
    select distinct on (who) who, day, platform, installed, device, ip_hash, first_at
    from flag order by who, day, first_at nulls last),
  people as (
    select f.who, f.day, f.platform, f.installed, f.first_at,
      (select max(w.last_at) from public.app_visits w
         where w.device = f.device or (f.ip_hash is not null and w.ip_hash = f.ip_hash)) as last_at,
      (select w.uid from public.app_visits w
         where w.uid is not null and (w.device = f.device or (f.ip_hash is not null and w.ip_hash = f.ip_hash))
         order by w.last_at desc nulls last limit 1) as uid,
      (select coalesce(sum(w.hits),0) from public.app_visits w
         where w.device = f.device or (f.ip_hash is not null and w.ip_hash = f.ip_hash)) as opens
    from firsts f)
  select coalesce(json_agg(json_build_object(
      'day', p.day, 'first_at', p.first_at, 'last_at', p.last_at, 'platform', p.platform, 'installed', p.installed, 'opens', p.opens,
      'uid', p.uid, 'name', up.name, 'phone', up.phone, 'email', up.email,
      'joined', up.created_at) order by p.first_at desc nulls last), '[]'::json)
  into res
  from (select * from people order by first_at desc nulls last limit 500) p
  left join public.user_profiles up on up.user_id = p.uid;
  return res;
end $$;
revoke all on function public.admin_new_visitors(int) from public;
grant execute on function public.admin_new_visitors(int) to anon, authenticated;
