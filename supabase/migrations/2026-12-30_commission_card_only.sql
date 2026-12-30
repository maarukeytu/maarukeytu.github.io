-- No commission on bank transfer / cash payments (2026-12-30, the owner's ask: "In the
-- bank transfers no need of 1.5% to app"). The 1.5% applies only to orders paid by card
-- through Viyafaari's own BML gateway (payment_method 'bml'), where it comes off the store
-- payout. Auction wins keep 5% however they're paid. Fees already recorded are untouched.
create or replace function public.platform_fee_rate(p_order_id text)
 returns numeric
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select case
    when exists (select 1 from auction_listings al where al.order_id = p_order_id) then 0.05
    when exists (select 1 from orders o where o.id = p_order_id and o.payment_method = 'bml') then 0.015
    else 0 end;
$function$;
revoke all on function public.platform_fee_rate(text) from public, anon, authenticated;
