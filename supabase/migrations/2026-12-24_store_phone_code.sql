-- A store's contact number changes only with a text code to the NEW number
-- (2026-12-24, the owner's ask), except to the owner's own account number or
-- a number already on another of the owner's live stores, which are theirs.
-- The phone-otp edge function (purpose / action 'store') checks the code and
-- saves the number as the service role, which this guard lets through.

alter table public.phone_otps drop constraint if exists phone_otps_purpose_check;
alter table public.phone_otps add constraint phone_otps_purpose_check
  check (purpose = any (array['signup','reset','change','store']));

create or replace function public.phone_local(p text) returns text
language sql immutable as $$
  select case
    when d ~ '^960[79][0-9]{6}$' then substr(d, 4)
    else d end
  from (select regexp_replace(coalesce(p, ''), '\D', '', 'g') as d) x
$$;

create or replace function public.businesses_phone_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_new text := public.phone_local(new.phone);
begin
  -- The edge function (service role) and SQL run directly are let through.
  if current_user not in ('anon', 'authenticated') then return new; end if;
  if v_new = public.phone_local(old.phone) then return new; end if;
  if v_new <> '' and (
       exists (select 1 from user_profiles u where u.user_id = old.owner_id and public.phone_local(u.phone) = v_new)
    or exists (select 1 from businesses b where b.owner_id = old.owner_id and b.id <> old.id
                 and b.deleted_at is null and public.phone_local(b.phone) = v_new)
  ) then return new; end if;
  raise exception 'store_phone_needs_code';
end $$;

drop trigger if exists businesses_phone_guard on public.businesses;
create trigger businesses_phone_guard before update of phone on public.businesses
  for each row execute function public.businesses_phone_guard();
