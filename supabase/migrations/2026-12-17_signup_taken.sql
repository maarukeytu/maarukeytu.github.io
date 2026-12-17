-- Sign-up checks the mobile number and the email together before a code is sent
-- (2026-12-17, the owner's ask: an email may be used by one account only, and the
-- form should mark both boxes at once). Answers only true / false for each.
create or replace function public.signup_taken(p_phone text, p_email text)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'phone', nullif(trim(p_phone), '') is not null
             and exists (select 1 from user_profiles where phone = trim(p_phone)),
    'email', nullif(trim(p_email), '') is not null
             and exists (select 1 from user_profiles where lower(email) = lower(trim(p_email)))
  );
$$;
revoke all on function public.signup_taken(text, text) from public;
grant execute on function public.signup_taken(text, text) to anon, authenticated;
