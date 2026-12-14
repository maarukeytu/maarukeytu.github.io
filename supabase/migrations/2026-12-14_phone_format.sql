-- Account mobile numbers (2026-12-14, the owner's ask): exactly 7 digits starting
-- with 7 or 9. One account per number is already enforced (user_profiles_phone_key).
-- Every saved number already matches; NULL (no number yet) is still allowed.
alter table public.user_profiles
  add constraint user_profiles_phone_format check (phone is null or phone ~ '^[79][0-9]{6}$');

-- Supabase advisor: fix the search path of two functions.
alter function public.orders_rental_handed_at() set search_path = public;
alter function public.auction_pay_deadline(public.auction_listings) set search_path = public;
