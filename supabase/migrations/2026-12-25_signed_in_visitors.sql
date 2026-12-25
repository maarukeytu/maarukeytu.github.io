-- App visits → Signed-in people: who they are (2026-12-25, the owner's ask: "Signed in
-- peoples must be seen by super admin"). One row per account that opened the app signed
-- in during the period, with their name / phone / email, days visited, times opened,
-- first and last time in the period and the device they used last. Admins only.

create or replace function public.admin_signed_in_visitors(p_days int default 30)
returns json language plpgsql security definer set search_path = public as $$
declare
  n int := greatest(1, least(coalesce(p_days,30), 365));
  today date := (now() at time zone 'Indian/Maldives')::date;
  d0 date := today - (n - 1);
  res json;
begin
  if not public.is_admin() then raise exception 'not_admin'; end if;
  with v as (select * from public.app_visits where uid is not null and day between d0 and today),
  agg as (
    select uid, count(distinct day) as days, coalesce(sum(hits),0) as opens,
      min(first_at) as first_at, max(last_at) as last_at,
      (array_agg(platform order by last_at desc))[1] as platform,
      bool_or(installed) as installed
    from v group by uid)
  select coalesce(json_agg(json_build_object(
      'uid', a.uid, 'days', a.days, 'opens', a.opens, 'first_at', a.first_at, 'last_at', a.last_at,
      'platform', a.platform, 'installed', a.installed,
      'name', up.name, 'phone', up.phone, 'email', up.email, 'joined', up.created_at)
      order by a.last_at desc), '[]'::json)
  into res
  from (select * from agg order by last_at desc limit 1000) a
  left join public.user_profiles up on up.user_id = a.uid;
  return res;
end $$;
revoke all on function public.admin_signed_in_visitors(int) from public;
grant execute on function public.admin_signed_in_visitors(int) to anon, authenticated;
