-- Header ads: an optional wide (about 3.3 : 1) picture or video for PC and
-- tablets (2026-12-17, the owner's ask: the 2 : 1 ads were cut on the PC banner).
-- Phones keep image_url. Only the admin sets it (the "admin update header ads"
-- policy already allows the update).
alter table public.header_ads add column if not exists image_url_pc text;
