-- Store and rider details stay private (2026-12-25, security audit, the owner's ask:
-- "Make sure users can only access what they are supposed to").
-- Before: anyone could read every store's phone, owner name, bank account and map
-- point, and every rider's phone and GPS, straight from the public API.
-- After: those columns can't be read by visitors or signed-in people directly.
-- business_private() / delivery_private() hand them out only to:
--   the store's / rider's own account, the admin, and people with an order
--   (or rental booking) with that store / rider.
-- has_bank (true / false only) stays public, so checkout can still tell whether a
-- store takes bank transfers. Nothing changes for edge functions (service role)
-- or SECURITY DEFINER functions.
-- Apply AFTER the app version that reads stores column by column is live.

begin;

-- 1. A public yes / no for "this store has a bank account".
alter table public.businesses
  add column if not exists has_bank boolean
  generated always as (coalesce(trim(account_number), '') <> '' and coalesce(trim(account_name), '') <> '') stored;

-- 2. Policies that read the bank number now read has_bank instead.
do $$
declare p record; q text; c text;
begin
  for p in select schemaname, tablename, policyname, qual, with_check from pg_policies
           where schemaname = 'public' and (coalesce(qual,'') || coalesce(with_check,'')) like '%account_number%' loop
    q := regexp_replace(coalesce(p.qual, ''), 'COALESCE\(TRIM\(BOTH FROM (\w+)\.account_number\), ''''::text\) <> ''''::text', '\1.has_bank', 'g');
    c := regexp_replace(coalesce(p.with_check, ''), 'COALESCE\(TRIM\(BOTH FROM (\w+)\.account_number\), ''''::text\) <> ''''::text', '\1.has_bank', 'g');
    if q <> '' and q is distinct from p.qual then
      execute format('alter policy %I on %I.%I using (%s)', p.policyname, p.schemaname, p.tablename, q);
    end if;
    if c <> '' and c is distinct from p.with_check then
      execute format('alter policy %I on %I.%I with check (%s)', p.policyname, p.schemaname, p.tablename, c);
    end if;
  end loop;
end $$;

-- 3. Hide the private columns from direct reads.
revoke select on public.businesses from anon, authenticated;
grant select (id, owner_id, name, tier, join_date, paid_at, category, category_other_name, rating,
              address, island, storefront, item_limit, logo_url, kind, extension_until,
              items_held_at, last_auction_at, deleted_at, has_bank)
  on public.businesses to anon, authenticated;

revoke select on public.delivery_persons from anon, authenticated;
grant select (id, user_id, name, island, online) on public.delivery_persons to anon, authenticated;

-- 4. Who may see a store's private details.
create or replace function public.business_private()
returns table (id text, owner_name text, phone text, account_name text, account_number text, lat double precision, lng double precision)
language sql stable security definer set search_path = public as $$
  select b.id, b.owner_name, b.phone, b.account_name, b.account_number, b.lat::double precision, b.lng::double precision
  from businesses b
  where public.app_uid() is not null and (
       public.is_admin()
    or b.owner_id = public.app_uid()
    or exists (select 1 from orders o where o.business_id = b.id and o.customer_id = public.app_uid())
    or exists (select 1 from rental_bookings k where k.business_id = b.id and k.customer_id = public.app_uid())
    or exists (select 1 from orders o join delivery_persons d on d.id = o.delivery_person_id
               where o.business_id = b.id and d.user_id = public.app_uid())
  )
$$;
revoke all on function public.business_private() from public;
grant execute on function public.business_private() to anon, authenticated;

create or replace function public.delivery_private()
returns table (id text, phone text, lat double precision, lng double precision, location_updated_at timestamptz)
language sql stable security definer set search_path = public as $$
  select d.id, d.phone, d.lat::double precision, d.lng::double precision, d.location_updated_at
  from delivery_persons d
  where public.app_uid() is not null and (
       public.is_admin()
    or d.user_id = public.app_uid()
    or exists (select 1 from orders o where o.delivery_person_id = d.id and (
                 o.customer_id = public.app_uid()
              or exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())))
  )
$$;
revoke all on function public.delivery_private() from public;
grant execute on function public.delivery_private() to anon, authenticated;

-- 5. Safety check: stop (and undo everything above) if any policy or
--    SECURITY INVOKER function still reads a hidden column as the visitor.
do $$
declare bad text;
begin
  select string_agg(tablename || '.' || policyname, ', ') into bad from pg_policies
   where schemaname = 'public'
     and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) ~* '(account_number|account_name|owner_name|location_updated_at)';
  if bad is not null then raise exception 'private_details_check: policies still read hidden columns: %', bad; end if;

  select string_agg(p.proname, ', ') into bad from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and not p.prosecdef and p.prolang <> 13
     and p.prosrc ~* '\m(businesses|delivery_persons)\M'
     and p.prosrc ~* '(account_number|account_name|owner_name|location_updated_at|\m\w+\.(phone|lat|lng)\M|select\s+\*)';
  if bad is not null then raise exception 'private_details_check: functions to review first: %', bad; end if;
end $$;

commit;
