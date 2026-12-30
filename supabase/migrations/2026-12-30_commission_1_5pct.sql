-- Viyafaari's commission is 1.5% of sales (2026-12-30, the owner's ask: "App must charge
-- 1.5% commission on sales"). Buy now, rental and service orders pay 1.5%; auction wins keep
-- 5%. approve_order_payment (bank transfer / cash) reads its rate from here, so orders paid
-- from now on record it; fees already recorded are untouched. Stores pay it in the monthly
-- bill; on card payments through Viyafaari it comes off the store payout.
create or replace function public.platform_fee_rate(p_order_id text)
 returns numeric
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select case when exists (select 1 from auction_listings al where al.order_id = p_order_id) then 0.05 else 0.015 end;
$function$;
revoke all on function public.platform_fee_rate(text) from public, anon, authenticated;
