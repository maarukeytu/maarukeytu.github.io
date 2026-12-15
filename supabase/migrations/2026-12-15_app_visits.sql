-- App visits for the admin (2026-12-15, the owner's ask: "show app visits
-- button and when pressed show a popup chart of the application statistics").
-- One row per device per day (Maldives date). The device id is a random
-- string kept on the device; nothing about the person is stored except their
-- account id when signed in. Readable only through admin_app_stats().
create table if not exists public.app_visits (
  day date not null,
  device text not null,
  uid text,
  platform text not null default 'phone',     -- phone / tablet / pc
  installed boolean not null default false,   -- opened from the Home Screen app
  hits int not null default 1,                -- times the app was opened that day
  first_at timestamptz not null default now(),
  last_at timestamptz not null default now(),
  primary key (day, device)
);
create index if not exists app_visits_device on public.app_visits (device, day);
alter table public.app_visits enable row level security;   -- no policies: functions only

create or replace function public.log_app_visit(p_device text, p_platform text, p_installed boolean)
returns void language plpgsql security definer set search_path = public as $$
declare d date := (now() at time zone 'Indian/Maldives')::date;
begin
  if p_device is null or p_device !~ '^[a-z0-9]{12,40}$' then return; end if;
  if p_platform not in ('phone','tablet','pc') then p_platform := 'phone'; end if;
  insert into public.app_visits as v (day, device, uid, platform, installed)
  values (d, p_device, public.app_uid(), p_platform, coalesce(p_installed,false))
  on conflict (day, device) do update
    set hits = least(v.hits + 1, 1000), last_at = now(),
        uid = coalesce(excluded.uid, v.uid),
        installed = v.installed or excluded.installed,
        platform = excluded.platform;
end $$;
revoke all on function public.log_app_visit(text,text,boolean) from public;
grant execute on function public.log_app_visit(text,text,boolean) to anon, authenticated;

-- Statistics for the last p_days days (1–365), admins only.
create or replace function public.admin_app_stats(p_days int default 30)
returns json language plpgsql security definer set search_path = public as $$
declare
  n int := greatest(1, least(coalesce(p_days,30), 365));
  today date := (now() at time zone 'Indian/Maldives')::date;
  d0 date := today - (n - 1);
  res json;
begin
  if not public.is_admin() then raise exception 'not_admin'; end if;
  with firsts as (select device, min(day) first_day from public.app_visits group by device),
  days as (select generate_series(d0, today, interval '1 day')::date as day),
  per as (
    select v.day, count(*) visitors, sum(v.hits) visits,
           count(*) filter (where v.uid is not null) signed_in,
           count(*) filter (where f.first_day = v.day) new_visitors,
           count(*) filter (where v.platform='phone') phone,
           count(*) filter (where v.platform='tablet') tablet,
           count(*) filter (where v.platform='pc') pc,
           count(*) filter (where v.installed) installed
    from public.app_visits v join firsts f using (device)
    where v.day between d0 and today group by v.day),
  acc as (select (created_at at time zone 'Indian/Maldives')::date as day, count(*) as n
          from public.user_profiles where created_at >= d0 group by 1)
  select json_build_object(
    'days', n, 'from', d0, 'to', today,
    'daily', (select json_agg(json_build_object(
        'day', days.day, 'visitors', coalesce(per.visitors,0), 'visits', coalesce(per.visits,0),
        'signed_in', coalesce(per.signed_in,0), 'new', coalesce(per.new_visitors,0),
        'accounts', coalesce(acc.n,0)) order by days.day)
      from days left join per using (day) left join acc using (day)),
    'unique_visitors', (select count(distinct device) from public.app_visits where day between d0 and today),
    'unique_people', (select count(distinct uid) from public.app_visits where day between d0 and today and uid is not null),
    'visits', (select coalesce(sum(hits),0) from public.app_visits where day between d0 and today),
    'new_visitors', (select count(*) from firsts where first_day between d0 and today),
    'new_accounts', (select count(*) from public.user_profiles where created_at >= d0),
    'phone', (select count(distinct device) from public.app_visits where day between d0 and today and platform='phone'),
    'tablet', (select count(distinct device) from public.app_visits where day between d0 and today and platform='tablet'),
    'pc', (select count(distinct device) from public.app_visits where day between d0 and today and platform='pc'),
    'installed', (select count(distinct device) from public.app_visits where day between d0 and today and installed),
    'today', (select count(*) from public.app_visits where day = today),
    'since', (select min(day) from public.app_visits)
  ) into res;
  return res;
end $$;
revoke all on function public.admin_app_stats(int) from public;
grant execute on function public.admin_app_stats(int) to anon, authenticated;

-- Keep two years.
do $$ begin
  perform cron.unschedule('purge-app-visits') where exists (select 1 from cron.job where jobname='purge-app-visits');
  perform cron.schedule('purge-app-visits', '40 20 * * *', $c$delete from public.app_visits where day < current_date - 730$c$);
end $$;
