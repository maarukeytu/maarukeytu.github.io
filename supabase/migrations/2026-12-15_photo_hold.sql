-- Items without a photo (2026-12-15, the owner's ask): in Admin → Item approvals
-- the admin can pause items that have no photo for a number of days, so the
-- store adds one. While items.photo_due_at is set the item is hidden from
-- customers. Adding a photo clears it by itself. Items still without a photo
-- after the date are deleted by the hourly job below.
--
-- Also: admins could not read orders at all (no policy), so the Dashboard and
-- Admin → Orders were always empty. Admins may now read every order.

alter table public.items add column if not exists photo_due_at timestamptz;

create or replace function public.item_has_photo(p_image_url text, p_images jsonb)
returns boolean language sql immutable as $$
  select coalesce(p_image_url, '') <> ''
      or (jsonb_typeof(p_images) = 'array' and exists (
            select 1 from jsonb_array_elements_text(p_images) e where coalesce(e, '') <> ''))
$$;

-- Stores can't set or move the date; a photo clears it.
create or replace function public.items_photo_hold_guard()
returns trigger language plpgsql set search_path = public as $$
begin
  if current_user in ('anon', 'authenticated') and not public.is_admin() then
    if TG_OP = 'INSERT' then NEW.photo_due_at := null;
    else NEW.photo_due_at := OLD.photo_due_at; end if;
  end if;
  if NEW.photo_due_at is not null and public.item_has_photo(NEW.image_url, NEW.images) then
    NEW.photo_due_at := null;
  end if;
  return NEW;
end $$;
drop trigger if exists items_photo_hold_guard on public.items;
create trigger items_photo_hold_guard before insert or update on public.items
  for each row execute function public.items_photo_hold_guard();

-- Customers don't see items waiting for a photo.
drop policy if exists "public read items" on public.items;
create policy "public read items" on public.items for select using (
  ((approval_status = 'approved') and (not paused) and (held_at is null) and (photo_due_at is null))
  or exists (select 1 from businesses b where b.id = items.business_id and b.owner_id = app_uid())
  or is_admin());

-- Admin: give items p_days (1–30) to get a photo; 0 lifts it.
create or replace function public.admin_photo_hold(p_ids text[], p_days int)
returns setof items language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  if p_days is null or p_days < 0 or p_days > 30 then raise exception 'bad_days' using errcode = 'P0001'; end if;
  if p_days = 0 then
    return query update items set photo_due_at = null where id = any(p_ids) returning *;
    return;
  end if;
  return query update items set photo_due_at = now() + make_interval(days => p_days)
    where id = any(p_ids) and not public.item_has_photo(image_url, images) returning *;
  -- Tell each store once (one push per store per call).
  for r in select b.owner_id, b.id as biz, count(*) n, min(i.name) one
             from items i join businesses b on b.id = i.business_id
            where i.id = any(p_ids) and i.photo_due_at is not null
            group by b.owner_id, b.id loop
    begin
      perform public.queue_push(r.owner_id,
        case when r.n = 1 then 'Add a photo' else 'Add photos' end,
        case when r.n = 1 then '“' || r.one || '” is hidden until it has a photo. Add one within ' || p_days || ' day' || case when p_days = 1 then '' else 's' end || ' or it will be deleted'
             else r.n || ' items are hidden until they have a photo. Add photos within ' || p_days || ' day' || case when p_days = 1 then '' else 's' end || ' or they will be deleted' end,
        '/?n=bizitems', 'photo_need_' || r.biz);
    exception when others then null;
    end;
  end loop;
end $$;
revoke all on function public.admin_photo_hold(text[], int) from public;
grant execute on function public.admin_photo_hold(text[], int) to anon, authenticated;

-- Hourly: delete items whose photo date has passed and still have no photo.
create or replace function public.delete_photo_overdue_job()
returns text language plpgsql security definer set search_path = public as $$
declare it record; v_del int := 0; v_kept int := 0;
begin
  for it in select id from items where photo_due_at is not null and photo_due_at <= now()
                                   and not public.item_has_photo(image_url, images) loop
    begin
      delete from items where id = it.id;
      v_del := v_del + 1;
    exception when others then
      v_kept := v_kept + 1;   -- e.g. an auction with bids: try again next hour
    end;
  end loop;
  return format('deleted %s, kept for now %s', v_del, v_kept);
end $$;
revoke all on function public.delete_photo_overdue_job() from public, anon, authenticated;

select cron.unschedule('delete-photo-overdue') where exists (select 1 from cron.job where jobname = 'delete-photo-overdue');
select cron.schedule('delete-photo-overdue', '25 * * * *', 'select public.delete_photo_overdue_job()');

-- Admins read every order.
drop policy if exists "admin read orders" on public.orders;
create policy "admin read orders" on public.orders for select using (is_admin());
