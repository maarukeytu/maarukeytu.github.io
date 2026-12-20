-- Apartment leases (2026-12-20, the owner's ask: flats are leased for years, rent is paid
-- monthly and an advance of some months is taken). Apply BEFORE the app version that uses it:
-- the app reads items.lease_months / advance_months with every item.
--
-- items.lease_months   : 6, 12, 24 or 36 (Apartments & Houses monthly rentals only; null = not a lease)
-- items.advance_months : 1-6 months of rent taken up front (the app also keeps rental_deposit =
--                        advance_months x rent, so the existing price check is unchanged)
-- orders.lease_start   : the move-in date the renter picked
-- orders.lease_months  : the lease length copied from the item when the order was placed

alter table public.items add column if not exists lease_months int;
alter table public.items add column if not exists advance_months int;
alter table public.orders add column if not exists lease_start date;
alter table public.orders add column if not exists lease_months int;

do $$ begin
  alter table public.items add constraint items_lease_months_ok check (lease_months is null or lease_months in (6,12,24,36));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.items add constraint items_advance_months_ok check (advance_months is null or advance_months between 1 and 6);
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.orders add constraint orders_lease_months_ok check (lease_months is null or lease_months in (6,12,24,36));
exception when duplicate_object then null; end $$;
