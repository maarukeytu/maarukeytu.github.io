# Apartment leases (Apartments & Houses rentals)

## Why
Flats in the Maldives are leased, not rented by the day: the landlord sets how long (years),
rent is paid every month, and an advance of some months is taken up front. Today every rental is
one order paid once for N days, so a landlord can't say "2-year lease, 3 months advance".

## Approaches
- **A. Terms in the app, first payment in the app (picked by the owner).** The listing carries the
  lease terms; the renter requests a lease with a move-in date and pays advance + first month
  through the normal rental order (bank slip / cash). Monthly rent after that is paid to the
  landlord directly.
- B. Monthly rent bills in the app (reminders, slip per month, paid / unpaid months). Bigger; later
  if landlords want it.

## Design (A)
- Only Apartments & Houses + Rental + Monthly. Every other rental stays exactly as it is.
- **Add / Edit item / Upload a list**: Monthly rent, **Lease length** (6 months, 1, 2, 3 years),
  **Advance** (1–6 months). The old Deposit box is hidden for leases.
- New columns `items.lease_months`, `items.advance_months`. On save the app sets
  `rental_deposit = advance_months × rent`, so the server's price check (rent ÷ 30 × days +
  deposit) needs no change.
- **Item page / cards**: "MVR 14,500 / month · 2-year lease · 3 months advance".
- **Rent popup** for a lease: no day / month counter and no "pay when I return it". It shows the
  terms, a **Move-in date** (today or later), and **Due now** = first month + advance, then
  "MVR 14,500 every month after, paid to the landlord". Order: `rental_days = 30`,
  `rental_fee_timing = upfront`, new `orders.lease_start`, `orders.lease_months`.
- **Orders** (renter, landlord, admin): "2-year lease from 1 Jan 2027 to 31 Dec 2028 · MVR 14,500 a
  month"; "due back" / overdue uses the lease end, not 30 days.
- Old monthly flats without lease terms keep working as today (deposit shown as before).
- Replaces the "How many months?" change (on the branch, not live).

## Non-goals
Monthly rent bills, reminders, late fees, renewals.

## Rollout
Migration `2026-12-20_apartment_lease.sql` (adds the 4 columns) must be run **before** this version
goes live: the app reads `lease_months` / `advance_months` with every item.
