-- One push for a batch of item approvals (2026-12-14, the owner's ask: approving
-- a bulk upload sent the store one notification per item, e.g. 23 at once).
--
-- queue_push_group() merges pushes made in the same transaction (same now())
-- for the same person and tag into one row that counts them: the first keeps
-- the single-item text, from the second on it says "N items …".
-- Used for: items approved / not approved (to the store) and "New from <store>"
-- (to followers). Price drops stay one per item.

alter table public.push_queue add column if not exists merge_n int not null default 1;

create or replace function public.queue_push_group(
  p_user text, p_tag text,
  p_title text, p_body text, p_url text,
  p_title_n text, p_body_n text, p_url_n text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_user is null then return; end if;
  update push_queue q
     set merge_n = q.merge_n + 1,
         title   = left(p_title_n, 120),
         body    = left(replace(p_body_n, '{n}', (q.merge_n + 1)::text), 240),
         url     = p_url_n
   where q.user_id = p_user and q.tag = p_tag
     and q.sent_at is null and q.created_at = now();
  if found then return; end if;
  perform queue_push(p_user, p_title, p_body, p_url, p_tag);
end $$;
revoke all on function public.queue_push_group(text,text,text,text,text,text,text,text) from public, anon, authenticated;

create or replace function public.push_on_item()
returns trigger language plpgsql security definer set search_path = public as $$
declare me text := public.app_uid(); owner text; sname text; r record; p_new numeric; p_old numeric;
begin
  begin
    select b.owner_id, b.name into owner, sname from businesses b where b.id = new.business_id;
    if new.approval_status is distinct from old.approval_status then
      if new.approval_status = 'approved' then
        if owner is distinct from me then
          perform queue_push_group(owner, 'items_ok_' || new.business_id,
            'Item approved', '“' || new.name || '” is live in your store', '/?item=' || new.id,
            'Items approved', '{n} items are live in your store', '/?n=bizitems');
        end if;
        if old.approval_status is distinct from 'approved' and coalesce(new.paused,false) = false then
          for r in select f.user_id from store_follows f where f.business_id = new.business_id and f.user_id is distinct from owner loop
            perform queue_push_group(r.user_id, 'follow_new_' || new.business_id,
              'New from ' || coalesce(sname, 'a store you follow'), '“' || new.name || '”', '/?item=' || new.id,
              'New from ' || coalesce(sname, 'a store you follow'), '{n} new items', '/?store=' || new.business_id);
          end loop;
        end if;
      elsif new.approval_status = 'rejected' then
        perform queue_push_group(owner, 'items_no_' || new.business_id,
          'Item not approved', '“' || new.name || '”' || coalesce(': ' || nullif(new.approval_note,''), ''), '/?n=bizitems',
          'Items not approved', '{n} items were not approved. Open My items to see why', '/?n=bizitems');
      end if;
    elsif new.approval_status = 'approved' and coalesce(new.paused,false) = false and new.listing_type = 'buy_now' then
      p_new := push_item_price(new); p_old := push_item_price(old);
      if p_new < p_old then
        for r in select l.user_id, l.price_at_like from item_likes l where l.item_id = new.id and l.price_at_like > p_new loop
          perform queue_push(r.user_id, 'Price drop',
            '“' || new.name || '”: ' || push_money(r.price_at_like) || ' → ' || push_money(p_new), '/?item=' || new.id, 'drop_' || new.id);
        end loop;
      end if;
    end if;
  exception when others then
    raise warning 'push_on_item: %', sqlerrm;
  end;
  return null;
end $$;
