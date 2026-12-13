-- New items get their share picture within minutes (2026-12-13, the owner's
-- ask). GitHub runs the "Share link pages" schedule only once or twice a day,
-- so every 2 minutes pg_cron calls the kick-share-pages edge function, which
-- compares a fingerprint of what the share pages show (share_pages_sig()) with
-- the last one it started a rebuild for, and if it changed starts the
-- workflow through GitHub's API (secret GITHUB_SHARE_TOKEN on the function).

create table if not exists public.share_pages_state (
  id int primary key default 1 check (id = 1),
  sig text,
  kicked_at timestamptz,
  last_result text
);
alter table public.share_pages_state enable row level security;   -- no policies: edge functions only

-- Fingerprint of every field tools/build-share-pages.mjs puts on a page.
create or replace function public.share_pages_sig()
returns text language sql stable security definer set search_path = public as $$
  select md5(
    coalesce((select string_agg(concat_ws('|', id, business_id, name, price, discount_percent, image_url,
                  images::text, listing_type, md5(coalesce(description,'')), paused), E'\n' order by id)
              from items where approval_status = 'approved'), '')
    || '#' ||
    coalesce((select string_agg(concat_ws('|', id, name, logo_url, (storefront->'slides')::text), E'\n' order by id)
              from businesses where deleted_at is null), ''));
$$;
revoke all on function public.share_pages_sig() from public, anon, authenticated;
grant execute on function public.share_pages_sig() to service_role;

select cron.unschedule('kick-share-pages') where exists (select 1 from cron.job where jobname = 'kick-share-pages');
select cron.schedule('kick-share-pages', '*/2 * * * *', $$
  select net.http_post(
    url := 'https://jbzyphtrcgrfnleocusp.supabase.co/functions/v1/kick-share-pages',
    headers := '{"Content-Type":"application/json"}'::jsonb,
    body := '{}'::jsonb,
    timeout_milliseconds := 20000);
$$);
