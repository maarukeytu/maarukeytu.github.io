-- Relist an ended auction with a new starting price and bid step (2026-12-11, the owner's ask:
-- "if the auction is ended and no one purchased show relisting button and a popup approval
-- which can edit the next time listing price and increment amount").
--
-- auction_relist(id, end_time, starting_price, increment, pay_hours) is for the store owner only.
-- It works when the auction is over and nobody bought it: no bids, the next bidder said no, or
-- the winner didn't pay in time (the same bookkeeping as auction_lapse_winner(id, 'relist', end):
-- the unpaid win is cancelled and recorded). An auction still marked active after its end time
-- is closed first. Bidding starts fresh from now; the item's price follows the starting price.

create or replace function public.auction_relist(
  p_auction_id text, p_end_time timestamptz, p_starting_price numeric, p_increment numeric, p_pay_hours int default null)
 returns setof public.auction_listings
 language plpgsql security definer set search_path to 'public'
as $$
declare a auction_listings%rowtype;
begin
  select * into a from auction_listings where id = p_auction_id;
  if not found then raise exception 'auction_not_found' using errcode = 'P0001'; end if;
  if not exists (select 1 from businesses b where b.id = a.business_id and b.owner_id = public.app_uid()) then
    raise exception 'not_your_auction' using errcode = 'P0001';
  end if;
  if a.end_time > now() then raise exception 'auction_running' using errcode = 'P0001'; end if;
  if p_starting_price is null or p_starting_price <= 0 or p_starting_price > 100000000 then
    raise exception 'bad_starting_price' using errcode = 'P0001';
  end if;
  if p_increment is null or p_increment <= 0 or p_increment > p_starting_price then
    raise exception 'bad_increment' using errcode = 'P0001';
  end if;
  if p_pay_hours is not null and p_pay_hours not in (12, 24, 48, 72) then
    raise exception 'bad_pay_hours' using errcode = 'P0001';
  end if;

  update auction_listings set status = 'ended' where id = a.id and status = 'active';
  -- checks who may relist (buyer paid / still has time) and resets the bidding
  perform public.auction_lapse_winner(a.id, 'relist', p_end_time);

  update auction_listings
     set starting_price = p_starting_price, bid_increment = p_increment,
         pay_hours = coalesce(p_pay_hours, pay_hours)
   where id = a.id;
  update items set price = p_starting_price where id = a.item_id and price is distinct from p_starting_price;
  return query select * from auction_listings where id = a.id;
end $$;
revoke all on function public.auction_relist(text, timestamptz, numeric, numeric, int) from public;
grant execute on function public.auction_relist(text, timestamptz, numeric, numeric, int) to anon, authenticated;
