-- Stores and personal sellers can delete their own store (2026-12-13, the
-- owner's ask: "shops must be able to delete their own shop in the settings so
-- that they can register a new shop on their number later").
--
-- A deleted store is kept as a row (orders, bills and support tickets point at
-- it, and customers' order history keeps its name from orders.business_name),
-- marked with deleted_at. Its items (and with them their auctions, bookings,
-- likes, reviews, questions), follows, header ads, featured requests, category
-- ideas and Swipe keys are removed. Nobody but the admin can read it any more,
-- and nothing can be changed on it. The account itself stays, so the same
-- person (same number / email) can register a new store later.
--
-- Not allowed while something is still open (error store_busy:<reasons>):
--   orders  - an order not finished (not delivered and not declined / cancelled)
--   rentals - a rental item still with a customer (handed over, not returned)
--   refunds - money to give back to a customer (payment_status refund_due)
--   bookings- a rental booking waiting or accepted for today or later
--   auctions- an auction still running with bids
--   fees    - Maarukeytu fees not paid yet, or an unpaid monthly bill

alter table public.businesses add column if not exists deleted_at timestamptz;

create or replace function public.store_delete_blockers(p_business_id text)
returns text[] language sql stable security definer set search_path = public as $$
  select array_remove(array[
    case when exists (select 1 from orders o where o.business_id = p_business_id
                        and o.rental_item_id is null
                        and o.status not in ('delivered','declined')) then 'orders' end,
    case when exists (select 1 from orders o where o.business_id = p_business_id
                        and o.rental_item_id is not null
                        and o.status not in ('declined')
                        and o.rental_returned_at is null) then 'rentals' end,
    case when exists (select 1 from orders o where o.business_id = p_business_id
                        and o.payment_status = 'refund_due') then 'refunds' end,
    case when exists (select 1 from rental_bookings bk where bk.business_id = p_business_id
                        and bk.status in ('pending','accepted')
                        and (bk.requested_date is null or bk.requested_date::date >= (now() at time zone 'Indian/Maldives')::date)) then 'bookings' end,
    case when exists (select 1 from auction_listings a where a.business_id = p_business_id
                        and a.status = 'active' and coalesce(a.bid_count,0) > 0) then 'auctions' end,
    case when exists (select 1 from orders o where o.business_id = p_business_id
                        and o.status <> 'declined' and coalesce(o.platform_fee_due,0) > 0 and o.fee_settled_at is null)
           or exists (select 1 from store_bills sb where sb.business_id = p_business_id and sb.status = 'unpaid') then 'fees' end
  ], null);
$$;
revoke all on function public.store_delete_blockers(text) from public;
grant execute on function public.store_delete_blockers(text) to anon, authenticated;

create or replace function public.delete_my_business(p_business_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  b businesses%rowtype;
  why text[];
  n int;
begin
  select * into b from businesses where id = p_business_id for update;
  if not found or b.deleted_at is not null then raise exception 'store_not_found'; end if;
  if b.owner_id is distinct from public.app_uid() then raise exception 'not_owner'; end if;
  why := public.store_delete_blockers(p_business_id);
  if array_length(why, 1) > 0 then raise exception 'store_busy:%', array_to_string(why, ','); end if;

  -- Ended auctions have no bids still running; let the item delete guard pass.
  delete from items where business_id = p_business_id;
  get diagnostics n = row_count;
  delete from auction_listings where business_id = p_business_id;
  delete from store_follows where business_id = p_business_id;
  delete from header_ads where business_id = p_business_id and status <> 'approved';
  update header_ads set ends_at = least(coalesce(ends_at, now()), now()) where business_id = p_business_id and status = 'approved';
  delete from featured_requests where business_id = p_business_id;
  delete from category_requests where business_id = p_business_id;
  delete from business_swipe_accounts where business_id = p_business_id;

  update businesses set deleted_at = now(), storefront = null where id = p_business_id;
  return jsonb_build_object('ok', true, 'items_removed', n);
end; $$;
revoke all on function public.delete_my_business(text) from public;
grant execute on function public.delete_my_business(text) to anon, authenticated;

-- Hidden from everyone but the admin once deleted.
drop policy if exists "public read businesses" on public.businesses;
create policy "public read businesses" on public.businesses for select
  using (deleted_at is null or public.is_admin());

-- Nothing can be added to or changed on a deleted store by its owner.
drop policy if exists "owner manage items" on public.items;
create policy "owner manage items" on public.items for all
  using (exists (select 1 from businesses b where b.id = items.business_id and b.owner_id = (select public.app_uid())))
  with check (exists (select 1 from businesses b where b.id = items.business_id and b.owner_id = (select public.app_uid()) and b.deleted_at is null));

create or replace function public.businesses_limit_guard()
 returns trigger language plpgsql set search_path to 'public' as $function$
begin
  if current_user not in ('anon', 'authenticated') or public.is_admin() then return NEW; end if;
  if TG_OP = 'INSERT' then
    NEW.item_limit := null; NEW.extension_until := null; NEW.items_held_at := null; NEW.last_auction_at := null;
    NEW.deleted_at := null;
  else
    if OLD.deleted_at is not null then raise exception 'store_deleted'; end if;
    NEW.item_limit := OLD.item_limit;
    NEW.extension_until := OLD.extension_until;
    NEW.items_held_at := OLD.items_held_at;
    NEW.last_auction_at := OLD.last_auction_at;
    NEW.deleted_at := OLD.deleted_at;
    if OLD.kind = 'personal' and NEW.kind is distinct from 'personal'
       and exists (select 1 from orders o join auction_listings al on al.order_id = o.id
                   where o.business_id = OLD.id and o.platform_fee_due > 0 and o.fee_settled_at is null) then
      raise exception 'auction_fee_unpaid';
    end if;
  end if;
  return NEW;
end; $function$;

-- The plain DELETE policy would drop the row and fail on its orders; deleting
-- goes through delete_my_business() only.
drop policy if exists "owner delete business" on public.businesses;
