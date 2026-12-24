-- Services (2026-12-24, the owner's ask: "People must be able to list the services they provide",
-- e.g. online tuition, AC repair, cleaning, photography; answered: a new Services tab, and both
-- contact the seller and request + pay in the app).
--
-- A service is an item with listing_type = 'service':
--   items.service_unit    : what the price is for: job, hour, session, day, week, month (null = job)
--   items.service_from    : true = the price is a starting price ("From MVR 300")
--   items.service_where   : where it's done, comma list of online, customer (at the customer's place), seller (at the seller's place)
--   items.service_booking : customers can book and pay in the app (default true); off = contact only
-- A booking is an ordinary order with one service line, placed as bank transfer / awaiting_approval
-- (like Buy now). The seller accepts it (and may set the final price first with set_service_price),
-- the customer uploads the slip, the seller confirms it, then marks it done (mark_order_handed_over).
--   orders.service_at   : the date / time the customer asked for (optional)
--   orders.service_note : what the customer needs
-- Services have no stock: the price guard skips the stock check and stock is never taken.

alter table public.items add column if not exists service_unit text;
alter table public.items add column if not exists service_from boolean not null default false;
alter table public.items add column if not exists service_where text;
alter table public.items add column if not exists service_booking boolean not null default true;
alter table public.orders add column if not exists service_at timestamptz;
alter table public.orders add column if not exists service_note text;

do $$ begin
  alter table public.items add constraint items_service_unit_ok
    check (service_unit is null or service_unit in ('job','hour','session','day','week','month'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.orders add constraint orders_service_note_len check (service_note is null or length(service_note) <= 1000);
exception when duplicate_object then null; end $$;

-- If listing_type has a CHECK constraint, let it take 'service' too.
do $$ declare c record; dropped boolean := false; begin
  for c in select con.conname, pg_get_constraintdef(con.oid) d from pg_constraint con
            where con.conrelid = 'public.items'::regclass and con.contype = 'c'
              and pg_get_constraintdef(con.oid) ilike '%listing_type%' and pg_get_constraintdef(con.oid) not ilike '%service%' loop
    execute format('alter table public.items drop constraint %I', c.conname);
    dropped := true;
  end loop;
  if dropped then
    alter table public.items add constraint items_listing_type_ok
      check (listing_type is null or listing_type in ('buy_now','auction','rental','service'));
  end if;
end $$;

-- ---------------------------------------------------------------- price check (adds service lines)
create or replace function public.orders_price_guard()
 returns trigger
 language plpgsql
 set search_path to 'public'
as $function$
declare
  ln jsonb; it record; v_expected numeric; v_qty numeric; v_sum numeric := 0; v_extra_max numeric := 0;
  v_rate numeric; v_rent numeric; v_dep numeric;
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
  if abs(coalesce(NEW.items_total, 0) - v_sum) > 0.01
     or coalesce(NEW.delivery_fee, 0) not in (0, 15, 20, 25)
     or coalesce(NEW.extra_delivery_fee, 0) > v_extra_max + 0.01
     or abs(coalesce(NEW.total, 0) - (v_sum + coalesce(NEW.delivery_fee, 0) + coalesce(NEW.extra_delivery_fee, 0))) > 0.01 then
    raise exception 'order_total_mismatch' using errcode = 'P0001';
  end if;
  return NEW;
end $function$;

-- ---------------------------------------------------------------- stock: never taken for services
create or replace function public.orders_take_stock()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare ln jsonb;
begin
  if NEW.stock_taken_at is not null or NEW.rental_item_id is not null
     or NEW.status in ('declined', 'cancelled')
     or not (NEW.payment_status in ('paid', 'settled') or NEW.status = 'delivered')
     or exists (select 1 from auction_listings a where a.order_id = NEW.id) then
    return NEW;
  end if;
  for ln in select * from jsonb_array_elements(coalesce(NEW.items, '[]'::jsonb)) loop
    update items set stock = greatest(0, coalesce(stock, 0) - coalesce((ln->>'qty')::int, 0))
     where id = ln->>'itemId' and business_id = NEW.business_id and coalesce(listing_type, 'buy_now') <> 'service';
  end loop;
  NEW.stock_taken_at := now();
  return NEW;
end $function$;

-- ---------------------------------------------------------------- the seller sets the final price before accepting
create or replace function public.set_service_price(p_order_id text, p_price numeric)
 returns setof orders
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  if p_price is null or p_price <= 0 or p_price > 1000000 then
    raise exception 'bad_price' using errcode = 'P0001';
  end if;
  return query
    update orders o set
      items = jsonb_build_array(jsonb_set(o.items->0, '{price}', to_jsonb(round(p_price, 2)))),
      items_total = round(p_price, 2),
      total = round(p_price, 2) + coalesce(o.extra_delivery_fee, 0)
    where o.id = p_order_id
      and o.payment_status = 'awaiting_approval'
      and o.status is distinct from 'declined' and o.status is distinct from 'cancelled'
      and jsonb_array_length(o.items) = 1
      and exists (select 1 from items i where i.id = o.items->0->>'itemId' and i.listing_type = 'service')
      and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
    returning o.*;
end $function$;
revoke all on function public.set_service_price(text, numeric) from public;
grant execute on function public.set_service_price(text, numeric) to anon, authenticated;
