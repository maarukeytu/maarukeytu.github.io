-- App visits → New visitors list, and all users / sellers / buyers (2026-12-20, the owner's
-- ask: "when pressed the new visits it must show the new visitors username and contacts as a
-- list and inside that part can show all the users sellers and buyers separately").
--
-- 1. user_profiles.name: the person's name, saved by the app after sign-in (the name was only
--    in Firebase before). Own row only, through the existing "self update own profile" policy.
-- 2. admin_new_visitors(p_days): the new visitors of the period (same "new" rule as
--    admin_app_stats: neither the device nor the IP hash seen on an earlier day), one row per
--    visitor, with the account's name / phone / email when they were signed in on any visit.
--    Admins only. Returns at most 500, newest first.

alter table public.user_profiles add column if not exists name text;
do $$ begin
  alter table public.user_profiles add constraint user_profiles_name_len check (name is null or char_length(name) <= 80);
exception when duplicate_object then null; end $$;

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
    select distinct on (who) who, day, platform, installed, device, ip_hash
    from flag order by who, day, first_at nulls last),
  people as (
    select f.who, f.day, f.platform, f.installed,
      (select w.uid from public.app_visits w
         where w.uid is not null and (w.device = f.device or (f.ip_hash is not null and w.ip_hash = f.ip_hash))
         order by w.last_at desc nulls last limit 1) as uid,
      (select coalesce(sum(w.hits),0) from public.app_visits w
         where w.device = f.device or (f.ip_hash is not null and w.ip_hash = f.ip_hash)) as opens
    from firsts f)
  select coalesce(json_agg(json_build_object(
      'day', p.day, 'platform', p.platform, 'installed', p.installed, 'opens', p.opens,
      'uid', p.uid, 'name', up.name, 'phone', up.phone, 'email', up.email,
      'joined', up.created_at) order by p.day desc), '[]'::json)
  into res
  from (select * from people order by day desc limit 500) p
  left join public.user_profiles up on up.user_id = p.uid;
  return res;
end $$;
revoke all on function public.admin_new_visitors(int) from public;
grant execute on function public.admin_new_visitors(int) to anon, authenticated;
