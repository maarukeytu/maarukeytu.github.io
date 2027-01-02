-- Supabase limits page (2027-01-02, the owner's ask): Admin → Dashboard →
-- Supabase limits shows how close the project is to the free plan's limits.
-- Admins only. Reads sizes only, never row contents.
create or replace function public.admin_supabase_usage()
returns json language plpgsql security definer set search_path = public, storage as $$
declare
  m0 timestamptz := date_trunc('month', now() at time zone 'Indian/Maldives') at time zone 'Indian/Maldives';
  res json;
begin
  if not public.is_admin() then raise exception 'not_admin'; end if;
  select json_build_object(
    'db_bytes', pg_database_size(current_database()),
    'storage_bytes', (select coalesce(sum((metadata->>'size')::bigint),0) from storage.objects),
    'storage_files', (select count(*) from storage.objects),
    'buckets', (select coalesce(json_agg(b order by b.bytes desc), '[]'::json) from (
        select bucket_id as name, count(*) as files, coalesce(sum((metadata->>'size')::bigint),0) as bytes
        from storage.objects group by bucket_id) b),
    'tables', (select coalesce(json_agg(t order by t.bytes desc), '[]'::json) from (
        select c.relname as name, pg_total_relation_size(c.oid) as bytes, c.reltuples::bigint as rows
        from pg_class c join pg_namespace n on n.oid = c.relnamespace
        where n.nspname = 'public' and c.relkind = 'r'
        order by pg_total_relation_size(c.oid) desc limit 8) t),
    'month_people', (select count(distinct uid) from public.app_visits where uid is not null and day >= m0::date),
    'month_visitors', (select count(distinct coalesce(ip_hash, device)) from public.app_visits where day >= m0::date),
    'month_start', m0::date
  ) into res;
  return res;
end $$;
revoke all on function public.admin_supabase_usage() from public;
grant execute on function public.admin_supabase_usage() to anon, authenticated;
