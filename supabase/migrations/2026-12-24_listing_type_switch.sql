-- Edit item: switch an item between Buy now, Auction and Rental (2026-12-24, the owner's ask).
--
-- 1. auction_listings.buy_now_price: an auction made from a Buy now item can
--    keep a Buy it now price. Buyers can buy it at that price until the first
--    bid; after that it is a normal auction.
-- 2. auction_buy_now(): the buyer takes it at the Buy it now price. Like a win:
--    the auction is settled, the order waits for the buyer to finish it
--    ("Complete your order"), and the pay-by time counts from now.
-- 3. auction_withdraw(): the store turns an auction with no bids back into a
--    Buy now or Rental listing. The auction row is kept as 'withdrawn'.

alter table public.auction_listings add column if not exists buy_now_price numeric;

create or replace function public.auction_buy_now(p_auction_id text, p_order_id text, p_customer_name text default null, p_customer_email text default null)
 returns setof orders
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare a auction_listings%rowtype; it items%rowtype; b businesses%rowtype;
begin
  if public.app_uid() is null then raise exception 'not_signed_in' using errcode = 'P0001'; end if;
  if p_order_id !~ '^ord_[A-Za-z0-9_]{3,40}$' then return; end if;
  select * into a from auction_listings where id = p_auction_id for update;
  if not found or a.buy_now_price is null or a.buy_now_price <= 0 then raise exception 'buy_now_unavailable' using errcode = 'P0001'; end if;
  if a.status <> 'active' or a.end_time <= now() or a.order_id is not null or coalesce(a.bid_count, 0) > 0 then
    raise exception 'buy_now_unavailable' using errcode = 'P0001';
  end if;
  select * into it from items where id = a.item_id;
  select * into b from businesses where id = a.business_id;
  if b.id is null or b.deleted_at is not null or it.id is null
     or it.approval_status is distinct from 'approved' or coalesce(it.paused, false) or it.held_at is not null then
    raise exception 'buy_now_unavailable' using errcode = 'P0001';
  end if;
  if b.owner_id = public.app_uid() then raise exception 'own_store' using errcode = 'P0001'; end if;
  if public.bid_blocked_until(public.app_uid()) is not null then
    raise exception 'bid_blocked:%', public.bid_blocked_until(public.app_uid()) using errcode = 'P0001';
  end if;
  insert into orders (id, business_id, business_name, customer_id, customer_email, customer_name, customer_phone,
                      items, items_total, delivery_fee, extra_delivery_fee, total, zone,
                      delivery_type, delivery_partner_payout, delivery_target_type,
                      payment_method, payment_status, status, created_at)
  values (p_order_id, b.id, b.name, public.app_uid(), p_customer_email, coalesce(nullif(p_customer_name, ''), 'Customer'), '',
          jsonb_build_array(jsonb_build_object('itemId', a.item_id, 'name', coalesce(it.name, 'Auction item') || ' · Buy it now', 'price', a.buy_now_price, 'qty', 1)),
          a.buy_now_price, 0, coalesce(it.extra_delivery_fee, 0), a.buy_now_price, null,
          case when coalesce(it.free_delivery, true) then 'free' else 'zone' end, null, 'person',
          null, 'awaiting_completion', 'placed', now());
  update auction_listings set status = 'settled', order_id = p_order_id, end_time = now(),
         current_highest_bid = a.buy_now_price, current_highest_bidder = public.app_uid()
   where id = a.id;
  return query select * from orders where id = p_order_id;
end $function$;
revoke all on function public.auction_buy_now(text, text, text, text) from public;
grant execute on function public.auction_buy_now(text, text, text, text) to anon, authenticated;

create or replace function public.auction_withdraw(p_auction_id text)
 returns setof auction_listings
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare a auction_listings%rowtype;
begin
  select * into a from auction_listings where id = p_auction_id for update;
  if not found or not exists (select 1 from businesses b where b.id = a.business_id and b.owner_id = public.app_uid()) then
    raise exception 'not_owner' using errcode = 'P0001';
  end if;
  if a.order_id is not null or coalesce(a.bid_count, 0) > 0 or a.status not in ('active', 'ended') then
    raise exception 'auction_has_bids' using errcode = 'P0001';
  end if;
  return query update auction_listings set status = 'withdrawn' where id = a.id returning *;
end $function$;
revoke all on function public.auction_withdraw(text) from public;
grant execute on function public.auction_withdraw(text) to anon, authenticated;
