-- Push notifications and the app-icon number while the app is closed
-- (2026-12-14, the owner's ask). Each device that allows notifications saves a
-- Web Push subscription (save_push_subscription). Triggers on orders, item
-- comments, support replies, auctions and items put a row in push_queue for the
-- person and wake the send-push edge function (pg_net); pg_cron also wakes it
-- every minute. claim_push_queue() gives each row out once and adds one to the
-- person's push_badge number, which the service worker puts on the app icon.
-- The open app writes its exact count back (set_push_badge), so the number
-- carries on from what the person last saw.

create table if not exists public.push_subscriptions (
  endpoint   text primary key,
  user_id    text not null,
  p256dh     text not null,
  auth       text not null,
  created_at timestamptz not null default now(),
  last_ok_at timestamptz
);
create index if not exists push_subscriptions_user on public.push_subscriptions(user_id);
alter table public.push_subscriptions enable row level security;   -- no policies: functions only

create table if not exists public.push_badge (
  user_id    text primary key,
  n          int not null default 0,
  updated_at timestamptz not null default now()
);
alter table public.push_badge enable row level security;

create table if not exists public.push_queue (
  id         bigserial primary key,
  user_id    text not null,
  title      text not null,
  body       text,
  url        text,
  tag        text,
  created_at timestamptz not null default now(),
  sent_at    timestamptz
);
create index if not exists push_queue_unsent on public.push_queue(id) where sent_at is null;
alter table public.push_queue enable row level security;

-- ---- called by the app ----
create or replace function public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text)
returns void language plpgsql security definer set search_path = public as $$
declare uid text := public.app_uid();
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if p_endpoint !~ '^https://' or length(p_endpoint) > 1000 or length(p_p256dh) > 200 or length(p_auth) > 100 then
    raise exception 'bad_subscription';
  end if;
  insert into push_subscriptions(endpoint, user_id, p256dh, auth)
  values (p_endpoint, uid, p_p256dh, p_auth)
  on conflict (endpoint) do update set user_id = excluded.user_id, p256dh = excluded.p256dh, auth = excluded.auth, created_at = now();
  -- at most 10 devices per person: the oldest go
  delete from push_subscriptions where user_id = uid and endpoint in (
    select endpoint from push_subscriptions where user_id = uid order by created_at desc offset 10);
end $$;

-- Knowing the endpoint means holding the subscription, so anyone may remove it
-- (sign-out runs it, and the token may already be gone).
create or replace function public.remove_push_subscription(p_endpoint text)
returns void language sql security definer set search_path = public as $$
  delete from push_subscriptions where endpoint = p_endpoint;
$$;

create or replace function public.set_push_badge(p_n int)
returns void language plpgsql security definer set search_path = public as $$
declare uid text := public.app_uid();
begin
  if uid is null then return; end if;
  insert into push_badge(user_id, n, updated_at) values (uid, greatest(0, least(coalesce(p_n,0), 999)), now())
  on conflict (user_id) do update set n = excluded.n, updated_at = now();
end $$;

grant execute on function public.save_push_subscription(text,text,text) to anon, authenticated;
grant execute on function public.remove_push_subscription(text) to anon, authenticated;
grant execute on function public.set_push_badge(int) to anon, authenticated;

-- ---- called by send-push (service role) ----
create or replace function public.claim_push_queue(p_limit int default 100)
returns table(id bigint, user_id text, title text, body text, url text, tag text, badge int)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare r record; b int;
begin
  for r in
    with c as (
      select q.id from push_queue q
      where q.sent_at is null and q.created_at > now() - interval '1 day'
      order by q.id limit p_limit for update skip locked)
    update push_queue q set sent_at = now() from c where q.id = c.id
    returning q.id, q.user_id, q.title, q.body, q.url, q.tag
  loop
    insert into push_badge as pb (user_id, n, updated_at) values (r.user_id, 1, now())
    on conflict (user_id) do update set n = least(pb.n + 1, 999), updated_at = now()
    returning pb.n into b;
    id := r.id; user_id := r.user_id; title := r.title; body := r.body; url := r.url; tag := r.tag; badge := b;
    return next;
  end loop;
end $$;
revoke all on function public.claim_push_queue(int) from public, anon, authenticated;
grant execute on function public.claim_push_queue(int) to service_role;

-- ---- queueing ----
create or replace function public.queue_push(p_user text, p_title text, p_body text, p_url text default '/', p_tag text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_user is null or not exists (select 1 from push_subscriptions where user_id = p_user) then return; end if;
  insert into push_queue(user_id, title, body, url, tag) values (p_user, left(p_title, 120), left(p_body, 240), p_url, p_tag);
  perform net.http_post(
    url := 'https://jbzyphtrcgrfnleocusp.supabase.co/functions/v1/send-push',
    headers := '{"Content-Type":"application/json"}'::jsonb,
    body := '{}'::jsonb,
    timeout_milliseconds := 20000);
end $$;
revoke all on function public.queue_push(text,text,text,text,text) from public, anon, authenticated;

create or replace function public.push_money(n numeric)
returns text language sql immutable set search_path = public as $$
  select 'MVR ' || to_char(coalesce(n,0), 'FM999999990.00');
$$;

create or replace function public.push_order_tag(p_id text)
returns text language sql immutable set search_path = public as $$ select '#' || upper(right(p_id, 5)); $$;

-- The same words the bell uses for a customer's order (customerNotifications()).
create or replace function public.push_order_text(o public.orders)
returns text language sql stable set search_path = public as $$
  select case
    when o.status in ('declined','cancelled') then
      case when o.payment_status = 'refund_due' then 'Cancelled. The store will refund you'
           when o.payment_status = 'refunded' then 'Cancelled and refunded'
           when o.expired_at is not null then 'Not paid in time. Cancelled'
           when o.cancelled_at is not null then 'Cancelled'
           else 'Declined by the store' end
    when o.payment_status = 'awaiting_completion' then 'You won. Add your payment details'
    when o.payment_status = 'pending_transfer' then 'Accepted. Waiting for your bank transfer'
    when o.payment_status = 'awaiting_swipe' then 'Accepted. Pay with Swipe'
    when o.payment_status = 'slip_uploaded' then 'Slip sent. Waiting for the store to confirm'
    when o.status = 'delivered' then case when o.rental_item_id is not null then 'Handed over to you' else 'Handed over' end
    when o.payment_status in ('paid','settled') then 'Payment confirmed'
    else null end;
$$;

create or replace function public.push_order_kind(o public.orders)
returns text language sql stable set search_path = public as $$
  select case when o.rental_item_id is not null then 'Rental order'
              when exists (select 1 from auction_listings a where a.order_id = o.id) then 'Auction order'
              else 'Order' end;
$$;

-- ---- triggers ----
create or replace function public.push_on_order()
returns trigger language plpgsql security definer set search_path = public as $$
declare me text := public.app_uid(); owner text; t_new text; t_old text; tag text := public.push_order_tag(new.id);
begin
  begin
    select b.owner_id into owner from businesses b where b.id = new.business_id;
    if tg_op = 'INSERT' then
      if owner is not null and owner is distinct from new.customer_id and owner is distinct from me then
        perform queue_push(owner,
          case when new.rental_item_id is not null then 'New rental ' else 'New order ' end || tag,
          coalesce(nullif(new.customer_name,''), 'A customer') || ' · ' || push_money(new.total),
          '/?n=bizorders', 'order_' || new.id);
      end if;
      if new.payment_status = 'awaiting_completion' and new.customer_id is distinct from me then
        perform queue_push(new.customer_id, 'You won the auction', tag || ' · Add your payment details', '/?n=orders', 'order_' || new.id);
      end if;
      return null;
    end if;
    -- UPDATE
    t_new := push_order_text(new); t_old := push_order_text(old);
    if t_new is not null and t_new is distinct from t_old and new.customer_id is distinct from me then
      perform queue_push(new.customer_id, push_order_kind(new) || ' ' || tag, t_new, '/?n=orders', 'order_' || new.id);
    end if;
    if owner is not null and owner is distinct from me then
      if new.payment_status = 'slip_uploaded' and old.payment_status is distinct from 'slip_uploaded' then
        perform queue_push(owner, 'Slip to check · ' || tag,
          coalesce(nullif(new.customer_name,''), 'A customer') || ' sent a bank slip for ' || push_money(new.total), '/?n=bizorders', 'order_' || new.id);
      elsif new.cancelled_at is not null and old.cancelled_at is null then
        perform queue_push(owner, 'Order cancelled · ' || tag,
          coalesce(nullif(new.customer_name,''), 'The customer') || ' cancelled this order', '/?n=bizorders', 'order_' || new.id);
      end if;
    end if;
  exception when others then
    raise warning 'push_on_order: %', sqlerrm;
  end;
  return null;
end $$;
drop trigger if exists orders_push on public.orders;
create trigger orders_push after insert or update of status, payment_status, cancelled_at on public.orders
  for each row execute function public.push_on_order();

create or replace function public.push_on_comment()
returns trigger language plpgsql security definer set search_path = public as $$
declare me text := public.app_uid(); owner text; nm text;
begin
  begin
    select i.name into nm from items i where i.id = new.item_id;
    nm := '“' || coalesce(nm, 'your item') || '”';
    if tg_op = 'INSERT' then
      select b.owner_id into owner from businesses b where b.id = new.business_id;
      if owner is not null and owner is distinct from new.author_id then
        perform queue_push(owner,
          case when new.kind = 'offer' then 'New offer: ' || push_money(new.offer_amount) else 'New question' end,
          'On ' || nm || ': ' || coalesce(new.body, ''), '/?item=' || new.item_id, 'cmt_' || new.id);
      end if;
      return null;
    end if;
    if new.author_id is distinct from me then
      if new.kind = 'offer' and new.offer_status in ('accepted','declined') and new.offer_status is distinct from old.offer_status then
        perform queue_push(new.author_id,
          case when new.offer_status = 'accepted' then 'Offer accepted' else 'Offer declined' end,
          case when new.offer_status = 'accepted' then 'Your offer of ' || push_money(new.offer_amount) || ' on ' || nm || ' was accepted. Buy it at that price'
               else 'Your offer on ' || nm || ' was declined' end,
          '/?item=' || new.item_id, 'cmt_' || new.id);
      elsif new.reply is not null and old.reply is null then
        perform queue_push(new.author_id, 'The seller answered you', 'On ' || nm || ': ' || new.reply, '/?item=' || new.item_id, 'cmt_' || new.id);
      end if;
    end if;
  exception when others then
    raise warning 'push_on_comment: %', sqlerrm;
  end;
  return null;
end $$;
drop trigger if exists item_comments_push on public.item_comments;
create trigger item_comments_push after insert or update of reply, offer_status on public.item_comments
  for each row execute function public.push_on_comment();

create or replace function public.push_on_support()
returns trigger language plpgsql security definer set search_path = public as $$
declare who text;
begin
  begin
    if new.from_admin then
      select t.user_id into who from support_tickets t where t.id = new.ticket_id;
      perform queue_push(who, 'Live support replied', coalesce(new.body, ''), '/?n=support', 'sup_' || new.ticket_id);
    end if;
  exception when others then
    raise warning 'push_on_support: %', sqlerrm;
  end;
  return null;
end $$;
drop trigger if exists support_messages_push on public.support_messages;
create trigger support_messages_push after insert on public.support_messages
  for each row execute function public.push_on_support();

create or replace function public.push_on_auction()
returns trigger language plpgsql security definer set search_path = public as $$
declare nm text;
begin
  begin
    select '“' || i.name || '”' into nm from items i where i.id = new.item_id;
    nm := coalesce(nm, 'an auction');
    -- outbid: the highest bidder changed while it was running
    if new.status = 'active' and old.current_highest_bidder is not null
       and new.current_highest_bidder is distinct from old.current_highest_bidder
       and coalesce(new.offer_round,0) = coalesce(old.offer_round,0) then
      perform queue_push(old.current_highest_bidder, 'You''ve been outbid',
        nm || ': highest bid now ' || push_money(new.current_highest_bid), '/?item=' || new.item_id, 'auc_' || new.id);
    end if;
    -- second chance offer to the next bidder
    if coalesce(new.offer_round,0) > coalesce(old.offer_round,0) and new.current_highest_bidder is not null then
      perform queue_push(new.current_highest_bidder, 'Second chance',
        'Buy ' || nm || ' for your bid of ' || push_money(new.current_highest_bid), '/?n=orders', 'auc_' || new.id);
    end if;
  exception when others then
    raise warning 'push_on_auction: %', sqlerrm;
  end;
  return null;
end $$;
drop trigger if exists auction_listings_push on public.auction_listings;
create trigger auction_listings_push after update of current_highest_bidder, offer_round on public.auction_listings
  for each row execute function public.push_on_auction();

create or replace function public.push_item_price(i public.items)
returns numeric language sql stable set search_path = public as $$
  select round(i.price * (1 - case when coalesce(i.discount_percent,0) > 0
                                     and (i.discount_until is null or i.discount_until > now())
                                   then i.discount_percent else 0 end / 100.0), 2);
$$;

create or replace function public.push_on_item()
returns trigger language plpgsql security definer set search_path = public as $$
declare me text := public.app_uid(); owner text; sname text; r record; p_new numeric; p_old numeric;
begin
  begin
    select b.owner_id, b.name into owner, sname from businesses b where b.id = new.business_id;
    if new.approval_status is distinct from old.approval_status then
      if new.approval_status = 'approved' then
        if owner is distinct from me then perform queue_push(owner, 'Item approved', '“' || new.name || '” is live in your store', '/?item=' || new.id, 'item_' || new.id); end if;
        if old.approval_status is distinct from 'approved' and coalesce(new.paused,false) = false then
          for r in select f.user_id from store_follows f where f.business_id = new.business_id and f.user_id is distinct from owner loop
            perform queue_push(r.user_id, 'New from ' || coalesce(sname, 'a store you follow'), '“' || new.name || '”', '/?item=' || new.id, 'item_' || new.id);
          end loop;
        end if;
      elsif new.approval_status = 'rejected' then
        perform queue_push(owner, 'Item not approved', '“' || new.name || '”' || coalesce(': ' || nullif(new.approval_note,''), ''), '/?n=bizitems', 'item_' || new.id);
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
drop trigger if exists items_push on public.items;
create trigger items_push after update of approval_status, price, discount_percent, discount_until on public.items
  for each row execute function public.push_on_item();

-- ---- backup sender and clean-up ----
select cron.unschedule('send-push') where exists (select 1 from cron.job where jobname = 'send-push');
select cron.schedule('send-push', '* * * * *', $$
  select net.http_post(
    url := 'https://jbzyphtrcgrfnleocusp.supabase.co/functions/v1/send-push',
    headers := '{"Content-Type":"application/json"}'::jsonb,
    body := '{}'::jsonb,
    timeout_milliseconds := 20000)
  where exists (select 1 from public.push_queue where sent_at is null and created_at > now() - interval '1 day');
$$);
select cron.unschedule('purge-push-queue') where exists (select 1 from cron.job where jobname = 'purge-push-queue');
select cron.schedule('purge-push-queue', '41 * * * *', $$
  delete from public.push_queue where created_at < now() - interval '2 days';
$$);
