-- Stores are read column by column since 2026-12-25 (private store details), so the
-- businesses.delivery column added on 2026-12-30 had no read grant and the whole stores
-- read failed ("Could not load businesses", checkout couldn't find the store).
grant select (delivery) on public.businesses to anon, authenticated;
