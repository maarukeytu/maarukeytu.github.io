-- Auction one piece of a Buy now item (2026-12-24, the owner's ask).
-- Edit item → Auction can take only the auctioned piece off Buy now: one piece
-- (e.g. the Medium) is listed as its own 1-piece auction and the Buy now item
-- keeps the rest (stock − 1). The auction remembers where the piece came from:
--   return_item_id  the Buy now item
--   return_opts     option values taken off that item because it was the last
--                   one (e.g. {"Size":["M"]}), put back with the piece
--   returned_at     set once the piece went back
-- Not sold (ended with nobody left to buy it, withdrawn, or its auction
-- deleted): the piece goes back, stock + 1 and the values re-added. Sold: it
-- stays off. Relisting a returned piece takes it off Buy now again.

alter table public.auction_listings add column if not exists return_item_id text;
alter table public.auction_listings add column if not exists return_opts jsonb;
alter table public.auction_listings add column if not exists returned_at timestamptz;

-- options + / − a set of values: {"Size":["S","L"]} + {"Size":["M"]} = {"Size":["S","L","M"]}
create or replace function public.opts_add(p_opts jsonb, p_add jsonb)
returns jsonb language plpgsql immutable as $$
declare k text; v jsonb; out jsonb := coalesce(p_opts, '{}'::jsonb);
begin
  if p_add is null or jsonb_typeof(p_add) <> 'object' then return p_opts; end if;
  for k, v in select * from jsonb_each(p_add) loop
    out := jsonb_set(out, array[k], coalesce(out->k, '[]'::jsonb) ||
      coalesce((select jsonb_agg(x) from jsonb_array_elements(v) x where not coalesce(out->k, '[]'::jsonb) @> jsonb_build_array(x)), '[]'::jsonb));
  end loop;
  return out;
end $$;

create or replace function public.opts_remove(p_opts jsonb, p_rm jsonb)
returns jsonb language plpgsql immutable as $$
declare k text; v jsonb; out jsonb := p_opts; left_ jsonb;
begin
  if p_opts is null or p_rm is null or jsonb_typeof(p_rm) <> 'object' then return p_opts; end if;
  for k, v in select * from jsonb_each(p_rm) loop
    if out ? k then
      left_ := coalesce((select jsonb_agg(x) from jsonb_array_elements(out->k) x where not v @> jsonb_build_array(x)), '[]'::jsonb);
      out := case when jsonb_array_length(left_) = 0 then out - k else jsonb_set(out, array[k], left_) end;
    end if;
  end loop;
  return case when out = '{}'::jsonb then null else out end;
end $$;

-- New auctions: the piece must come from the same store, and returned_at starts empty.
create or replace function public.auction_return_insert_guard()
returns trigger language plpgsql security invoker as $$
begin
  new.returned_at := null;
  if new.return_item_id is not null and not exists (
      select 1 from items where id = new.return_item_id and business_id = new.business_id and coalesce(listing_type,'buy_now') = 'buy_now') then
    new.return_item_id := null; new.return_opts := null;
  end if;
  return new;
end $$;
drop trigger if exists auction_return_insert_guard on public.auction_listings;
create trigger auction_return_insert_guard before insert on public.auction_listings
  for each row execute function public.auction_return_insert_guard();

-- Status changes: give the piece back when it didn't sell, take it again on a relist.
create or replace function public.auction_piece_return()
returns trigger language plpgsql security definer set search_path = public as $$
declare unsold boolean;
begin
  new.return_item_id := old.return_item_id; new.return_opts := old.return_opts;   -- set only when the auction is made
  if old.return_item_id is null then return new; end if;
  unsold := new.status = 'withdrawn'
         or (new.status = 'ended' and new.order_id is null and new.current_highest_bidder is null);
  if unsold and old.returned_at is null then
    update items set stock = coalesce(stock, 0) + 1, options = opts_add(options, new.return_opts)
     where id = new.return_item_id;
    new.returned_at := now();
  elsif new.status = 'active' and old.returned_at is not null then
    update items set stock = greatest(coalesce(stock, 0) - 1, 0), options = opts_remove(options, new.return_opts)
     where id = new.return_item_id;
    new.returned_at := null;
  else
    new.returned_at := old.returned_at;
  end if;
  return new;
end $$;
drop trigger if exists auction_piece_return on public.auction_listings;
create trigger auction_piece_return before update on public.auction_listings
  for each row execute function public.auction_piece_return();

-- The auction (or its item) deleted before it sold: the piece goes back too.
create or replace function public.auction_piece_return_on_delete()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.return_item_id is not null and old.returned_at is null and old.status <> 'settled' then
    update items set stock = coalesce(stock, 0) + 1, options = opts_add(options, old.return_opts)
     where id = old.return_item_id;
  end if;
  return old;
end $$;
drop trigger if exists auction_piece_return_on_delete on public.auction_listings;
create trigger auction_piece_return_on_delete before delete on public.auction_listings
  for each row execute function public.auction_piece_return_on_delete();

-- The store deletes the auction piece's own item: its auction is withdrawn,
-- which gives the piece back through auction_piece_return above.
create or replace function public.items_auction_piece_return()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update auction_listings set status = 'withdrawn'
   where item_id = old.id and return_item_id is not null and return_item_id <> old.id
     and returned_at is null and status in ('active', 'ended');
  return old;
end $$;
drop trigger if exists items_auction_piece_return on public.items;
create trigger items_auction_piece_return before delete on public.items
  for each row execute function public.items_auction_piece_return();
