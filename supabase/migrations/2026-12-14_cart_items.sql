-- The cart is saved to the account (2026-12-14, the owner's report: an item
-- added to the cart in the browser wasn't in the cart of the Home Screen app).
-- One row per cart line: key = the app's cart key (item id, then ::options or
-- ::@offer=…), qty 1–999. Own rows only; at most 300 lines per person.

create table if not exists public.cart_items (
  user_id    text not null,
  key        text not null,
  item_id    text not null references public.items(id) on delete cascade,
  qty        int  not null check (qty between 1 and 999),
  added_at   timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (user_id, key)
);
alter table public.cart_items enable row level security;
drop policy if exists "cart own" on public.cart_items;
create policy "cart own" on public.cart_items for all
  using (user_id = public.app_uid()) with check (user_id = public.app_uid());
grant select, insert, update, delete on public.cart_items to anon, authenticated;

create or replace function public.cart_items_guard()
returns trigger language plpgsql set search_path = public as $$
begin
  if split_part(new.key, '::', 1) <> new.item_id then raise exception 'cart_key_mismatch'; end if;
  if (select count(*) from cart_items c where c.user_id = new.user_id) >= 300 then raise exception 'cart_full'; end if;
  return new;
end $$;
drop trigger if exists cart_items_guard on public.cart_items;
create trigger cart_items_guard before insert on public.cart_items
  for each row execute function public.cart_items_guard();
