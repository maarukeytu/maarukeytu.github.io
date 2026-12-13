-- Changing the mobile number on an account needs a text code (2026-12-13, the
-- owner's ask). The phone-otp edge function (purpose / action 'change') checks
-- the code and saves the number with the service role; signed-in people can
-- no longer change a saved number themselves. Adding the first number to an
-- account without one (old email sign-ups, checkout) is still allowed, and the
-- number stays unique across accounts (user_profiles_phone_key).

alter table public.phone_otps drop constraint if exists phone_otps_purpose_check;
alter table public.phone_otps add constraint phone_otps_purpose_check
  check (purpose = any (array['signup','reset','change']));

create or replace function public.user_profiles_phone_guard()
returns trigger language plpgsql set search_path = public as $$
begin
  if current_user in ('anon','authenticated') and not public.is_admin()
     and OLD.phone is not null and NEW.phone is distinct from OLD.phone then
    raise exception 'phone_needs_code';
  end if;
  return NEW;
end; $$;
drop trigger if exists user_profiles_phone_guard on public.user_profiles;
create trigger user_profiles_phone_guard before update on public.user_profiles
  for each row execute function public.user_profiles_phone_guard();
