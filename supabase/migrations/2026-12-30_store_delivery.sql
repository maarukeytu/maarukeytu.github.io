-- Store delivery (2026-12-30, the owner's ask: "add the delivery part to app").
--
-- 1. businesses.delivery = {on, fee, islands}: the store delivers its own orders (there are
--    no riders yet). on (default true): offers delivery; fee (default 0 = free): what the
--    buyer pays in the store's own area (Greater Malé, or its own island); islands (default
--    true): also sends to other islands by boat, with the charge set when it confirms.
-- 2. orders_price_guard checks the delivery fee against the store's own setting (it used to
--    allow only the old rider zone fees 0 / 15 / 20 / 25) and works the route out itself.
-- 3. Orders still wait for the store to accept them, as before.
-- 4. approve_transfer_order: an order on the store's own island no longer needs a charge.
-- Apply BEFORE the app version that uses it goes live (the app reads businesses.delivery).

alter table public.businesses add column if not exists delivery jsonb;

create or replace function public.order_route(p_from text, p_to text)
 returns text language sql immutable set search_path to 'public' as $$
  select case
    when coalesce(nullif(p_from, ''), 'Malé') in ('Malé', 'Hulhumalé', 'Villimalé')
         and coalesce(nullif(p_to, ''), 'Malé') in ('Malé', 'Hulhumalé', 'Villimalé') then 'male_zone'
    when coalesce(nullif(p_from, ''), 'Malé') in ('Malé', 'Hulhumalé', 'Villimalé') then 'boat_to_island'
    when coalesce(nullif(p_to, ''), 'Malé') in ('Malé', 'Hulhumalé', 'Villimalé') then 'boat_to_male'
    when p_from = p_to then 'local'
    else null end
$$;

create or replace function public.orders_price_guard()
 returns trigger
 language plpgsql
 set search_path to 'public'
as $function$
declare
  ln jsonb; it record; v_expected numeric; v_qty numeric; v_sum numeric := 0; v_extra_max numeric := 0;
  v_rate numeric; v_rent numeric; v_dep numeric;
  b record; v_route text; v_fee numeric; v_has_service boolean := false;
begin
  if current_user not in ('anon', 'authenticated') then return NEW; end if;

  if NEW.payment_status = 'awaiting_completion' then
    raise exception 'use_settle_auction_win' using errcode = 'P0001';   -- auction orders come from settle_auction_win()
  end if;
  if coalesce(NEW.discount_amount, 0) <> 0 or coalesce(NEW.delivery_fee, 0) < 0 or coalesce(NEW.extra_delivery_fee, 0) < 0 then
    raise exception 'order_total_mismatch' using errcode = 'P0001';
  end if;

  if NEW.rental_item_id is not null then
    select i.* into it from items i where i.id = NEW.rental_item_id;
    if not found or it.business_id is distinct from NEW.business_id or it.listing_type <> 'rental'
       or it.approval_status <> 'approved' or coalesce(it.paused, false) or it.held_at is not null then
      raise exception 'item_unavailable' using errcode = 'P0001';
    end if;
    if coalesce(NEW.rental_days, 0) < 1 then raise exception 'order_total_mismatch' using errcode = 'P0001'; end if;
    v_rate := case when it.rental_rate_period = 'month' then it.price / 30 else it.price end;
    v_rent := v_rate * NEW.rental_days;
    v_dep := coalesce(it.rental_deposit, 0);
    if NEW.rental_fee_timing = 'on_return' and v_dep > 0 then
      v_expected := v_dep;
      if abs(coalesce(NEW.rental_fee_amount, 0) - v_rent) > 0.05 then raise exception 'price_changed' using errcode = 'P0001'; end if;
    else
      v_expected := v_rent + v_dep;
    end if;
    if abs(coalesce(NEW.items_total, 0) - v_expected) > 0.05 then raise exception 'price_changed' using errcode = 'P0001'; end if;
    if coalesce(NEW.extra_delivery_fee, 0) > coalesce(it.extra_delivery_fee, 0) + 0.01 then
      raise exception 'order_total_mismatch' using errcode = 'P0001';
    end if;
    if abs(coalesce(NEW.total, 0) - (NEW.items_total + coalesce(NEW.extra_delivery_fee, 0))) > 0.05 then
      raise exception 'order_total_mismatch' using errcode = 'P0001';
    end if;
    return NEW;
  end if;

  -- Buy now: every line against the live listing.
  if jsonb_typeof(NEW.items) <> 'array' or jsonb_array_length(NEW.items) = 0 then
    raise exception 'order_total_mismatch' using errcode = 'P0001';
  end if;
  for ln in select * from jsonb_array_elements(NEW.items) loop
    select i.* into it from items i where i.id = ln->>'itemId';
    if not found or it.business_id is distinct from NEW.business_id or coalesce(it.listing_type, 'buy_now') not in ('buy_now', 'service')
       or it.approval_status <> 'approved' or coalesce(it.paused, false) or it.held_at is not null then
      raise exception 'item_unavailable' using errcode = 'P0001';
    end if;
    v_qty := (ln->>'qty')::numeric;
    if v_qty is null or v_qty < 1 or v_qty <> trunc(v_qty) then raise exception 'order_total_mismatch' using errcode = 'P0001'; end if;
    if it.listing_type = 'service' then
      -- a service booking: one line, one booking, at the listed price, only when the seller takes bookings
      if v_qty <> 1 or jsonb_array_length(NEW.items) <> 1 or not coalesce(it.service_booking, true)
         or abs(coalesce((ln->>'price')::numeric, -1) - it.price) > 0.01 then
        raise exception 'price_changed' using errcode = 'P0001';
      end if;
      v_sum := v_sum + it.price;
      v_has_service := true;
      continue;
    end if;
    if v_qty > coalesce(it.stock, 0) then raise exception 'out_of_stock' using errcode = 'P0001'; end if;
    v_expected := null;
    if ln ? 'offerId' then
      select c.offer_amount into v_expected from item_comments c
       where c.id = ln->>'offerId' and c.item_id = it.id and c.kind = 'offer'
         and c.offer_status = 'accepted' and c.author_id = NEW.customer_id;
      if v_expected is null or v_qty <> 1
         or exists (select 1 from orders o where o.status not in ('declined', 'cancelled')
                    and o.items @> jsonb_build_array(jsonb_build_object('offerId', ln->>'offerId'))) then
        raise exception 'offer_unavailable' using errcode = 'P0001';
      end if;
    else
      -- a sale with an end time counts only until then
      v_expected := case when coalesce(it.discount_percent, 0) > 0 and (it.discount_until is null or it.discount_until > now())
                         then round(it.price * (1 - it.discount_percent / 100.0), 2) else it.price end;
    end if;
    if abs(coalesce((ln->>'price')::numeric, -1) - v_expected) > 0.01 then
      raise exception 'price_changed' using errcode = 'P0001';
    end if;
    v_sum := v_sum + (ln->>'price')::numeric * v_qty;
    v_extra_max := v_extra_max + coalesce(it.extra_delivery_fee, 0);
  end loop;
  -- Delivery by the store itself (2026-12-30): pickup has no fee; in the store's own area
  -- (Greater Malé, or its own island) the fee is the store's own; to another island by boat
  -- the store sets the charge when it confirms the order, so the order waits for it.
  select x.island, x.delivery into b from businesses x where x.id = NEW.business_id;
  if coalesce(NEW.delivery_target_type, 'pickup') = 'pickup' then
    if coalesce(NEW.delivery_fee, 0) <> 0 or coalesce(NEW.extra_delivery_fee, 0) <> 0 then
      raise exception 'order_total_mismatch' using errcode = 'P0001';
    end if;
  else
    if coalesce((b.delivery->>'on')::boolean, true) is not true then
      raise exception 'no_delivery' using errcode = 'P0001';
    end if;
    v_route := public.order_route(b.island, NEW.dest_island);
    if v_route is null or v_route is distinct from NEW.route then
      raise exception 'no_delivery' using errcode = 'P0001';
    end if;
    if v_route in ('male_zone', 'local') then
      v_fee := greatest(0, coalesce((b.delivery->>'fee')::numeric, 0));
      if abs(coalesce(NEW.delivery_fee, 0) - v_fee) > 0.01 then
        raise exception 'price_changed' using errcode = 'P0001';
      end if;
    else
      if coalesce((b.delivery->>'islands')::boolean, true) is not true then
        raise exception 'no_delivery' using errcode = 'P0001';
      end if;
      if coalesce(NEW.delivery_fee, 0) <> 0 or NEW.payment_status <> 'awaiting_approval' then
        raise exception 'order_total_mismatch' using errcode = 'P0001';
      end if;
    end if;
  end if;
  -- Straight to payment (no "wait for the store") only for bank transfers whose total is known.
  if NEW.payment_status = 'pending_transfer' and (v_has_service or NEW.payment_method <> 'transfer') then
    raise exception 'order_total_mismatch' using errcode = 'P0001';
  end if;
  if abs(coalesce(NEW.items_total, 0) - v_sum) > 0.01
     or coalesce(NEW.extra_delivery_fee, 0) > v_extra_max + 0.01
     or abs(coalesce(NEW.total, 0) - (v_sum + coalesce(NEW.delivery_fee, 0) + coalesce(NEW.extra_delivery_fee, 0))) > 0.01 then
    raise exception 'order_total_mismatch' using errcode = 'P0001';
  end if;
  return NEW;
end $function$;

-- Every order still waits for the store to accept it (the owner's ask: buying stays as before),
-- so the earlier "pay now" insert policy is not created; drop it if it was.
drop policy if exists "customer insert order to pay now" on public.orders;

create or replace function public.approve_transfer_order(p_order_id text, p_delivery_charge numeric default null)
returns setof public.orders language plpgsql security definer set search_path = public as $$
begin
  if p_delivery_charge is not null and (p_delivery_charge < 0 or p_delivery_charge > 10000) then
    raise exception 'invalid_delivery_charge' using errcode = 'P0001';
  end if;
  return query
    update orders o set
      payment_status = 'pending_transfer',
      delivery_fee = case when o.route in ('boat_to_island','boat_to_male') then p_delivery_charge else o.delivery_fee end,
      delivery_partner_payout = case when o.route in ('boat_to_island','boat_to_male') then 0 else o.delivery_partner_payout end,
      total = case when o.route in ('boat_to_island','boat_to_male')
                   then greatest(0, coalesce(o.items_total,0) - coalesce(o.discount_amount,0)) + p_delivery_charge + coalesce(o.extra_delivery_fee,0)
                   else o.total end
    where o.id = p_order_id
      and o.payment_method = 'transfer' and o.payment_status = 'awaiting_approval'
      and o.rental_item_id is null
      and o.status is distinct from 'declined'
      and (o.route is null or o.route in ('male_zone','local') or p_delivery_charge is not null)
      and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
    returning o.*;
end;
$$;
grant execute on function public.approve_transfer_order(text, numeric) to anon, authenticated;

-- ---------------------------------------------------------------- riders (2026-12-30, "switch on riders part")
-- A store hands a paid delivery order to riders on its island for the pay it offers, or
-- takes the request back while no rider has taken it. Riders then work as before.
create or replace function public.request_rider(p_order_id text, p_payout numeric)
returns setof public.orders language plpgsql security definer set search_path = public as $$
begin
  if p_payout is null or p_payout < 1 or p_payout > 1000 then
    raise exception 'bad_price' using errcode = 'P0001';
  end if;
  return query
    update orders o set ready_for_pickup = true, self_delivery = false,
           delivery_partner_payout = round(p_payout, 2)
    where o.id = p_order_id
      and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
      and o.rental_item_id is null
      and o.delivery_person_id is null and o.pending_rider_id is null
      and coalesce(o.delivery_target_type, 'pickup') <> 'pickup'
      and o.payment_status in ('paid', 'settled')
      and o.status not in ('delivered', 'declined', 'cancelled')
    returning o.*;
end;
$$;
grant execute on function public.request_rider(text, numeric) to anon, authenticated;

create or replace function public.cancel_rider_request(p_order_id text)
returns setof public.orders language sql security definer set search_path = public as $$
  update orders o set ready_for_pickup = false, delivery_partner_payout = 0
  where o.id = p_order_id
    and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
    and o.ready_for_pickup and o.delivery_person_id is null
    and o.status not in ('delivered', 'declined', 'cancelled')
  returning o.*;
$$;
grant execute on function public.cancel_rider_request(text) to anon, authenticated;
