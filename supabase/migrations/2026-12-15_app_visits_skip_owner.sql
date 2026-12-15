-- App visits leave out the owner and the admins (2026-12-15, the owner's ask:
-- "Leave me out"). A browser that is signed in as one of them once is
-- remembered in app_visit_ignored_devices, its rows are removed, and it is
-- never counted again, signed in or not.
create table if not exists public.app_visit_ignored_devices (
  device text primary key,
  added_at timestamptz not null default now()
);
alter table public.app_visit_ignored_devices enable row level security;   -- no policies

create or replace function public.app_visit_skip_uid(p_uid text)
returns boolean language sql stable security definer set search_path = public as $$
  select p_uid is not null and (
    exists (select 1 from public.admins where user_id = p_uid)
    or exists (select 1 from public.store_limit_exempt where user_id = p_uid));
$$;
revoke all on function public.app_visit_skip_uid(text) from public, anon, authenticated;

create or replace function public.log_app_visit(p_device text, p_platform text, p_installed boolean)
returns void language plpgsql security definer set search_path = public as $$
declare d date := (now() at time zone 'Indian/Maldives')::date;
        u text := public.app_uid();
begin
  if p_device is null or p_device !~ '^[a-z0-9]{12,40}$' then return; end if;
  if exists (select 1 from public.app_visit_ignored_devices where device = p_device) then return; end if;
  if public.app_visit_skip_uid(u) then
    insert into public.app_visit_ignored_devices (device) values (p_device) on conflict do nothing;
    delete from public.app_visits where device = p_device;
    return;
  end if;
  if p_platform not in ('phone','tablet','pc') then p_platform := 'phone'; end if;
  insert into public.app_visits as v (day, device, uid, platform, installed)
  values (d, p_device, u, p_platform, coalesce(p_installed,false))
  on conflict (day, device) do update
    set hits = least(v.hits + 1, 1000), last_at = now(),
        uid = coalesce(excluded.uid, v.uid),
        installed = v.installed or excluded.installed,
        platform = excluded.platform;
end $$;
revoke all on function public.log_app_visit(text,text,boolean) from public;
grant execute on function public.log_app_visit(text,text,boolean) to anon, authenticated;

-- Browsers already counted while signed in as the owner / an admin.
insert into public.app_visit_ignored_devices (device)
  select distinct device from public.app_visits where public.app_visit_skip_uid(uid)
  on conflict do nothing;
delete from public.app_visits where device in (select device from public.app_visit_ignored_devices);
