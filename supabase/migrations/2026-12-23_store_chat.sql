-- Chat with the store (2026-12-23, the owner's ask: "The customers must be able
-- to ask about any products and chat with stores"; public questions under an
-- item are replaced by a private chat between a customer and a store).
--
-- One conversation per customer per store (chat_threads); each message can
-- carry the item it is about (chat_messages.item_id). Only the customer, the
-- store's owner and admins can read a conversation. Who sent a message is set
-- by the server. The other side gets a push (queue_push from
-- 2026-12-14_web_push.sql), which opens the chat (?n=chat&t=<thread id>).

create table if not exists public.chat_threads (
  id text primary key,
  business_id text not null references public.businesses(id) on delete cascade,
  customer_id text not null default public.app_uid(),
  customer_name text,
  last_text text,
  last_from text check (last_from in ('customer','store')),
  last_at timestamptz not null default now(),
  customer_read_at timestamptz,
  store_read_at timestamptz,
  created_at timestamptz not null default now(),
  unique (business_id, customer_id)
);
create index if not exists chat_threads_customer_idx on public.chat_threads (customer_id, last_at desc);
create index if not exists chat_threads_business_idx on public.chat_threads (business_id, last_at desc);

create table if not exists public.chat_messages (
  id text primary key,
  thread_id text not null references public.chat_threads(id) on delete cascade,
  sender_id text not null default public.app_uid(),
  from_store boolean not null default false,
  body text not null check (length(body) between 1 and 2000),
  item_id text,
  created_at timestamptz not null default now()
);
create index if not exists chat_messages_thread_idx on public.chat_messages (thread_id, created_at);
create index if not exists chat_messages_sender_idx on public.chat_messages (sender_id, created_at desc);

-- Is the signed-in person in this conversation (as customer or store owner)?
create or replace function public.chat_in_thread(p_thread text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from chat_threads t join businesses b on b.id = t.business_id
    where t.id = p_thread and (t.customer_id = public.app_uid() or b.owner_id = public.app_uid()));
$$;

create or replace function public.chat_thread_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare owner text;
begin
  NEW.customer_id := public.app_uid();
  if NEW.customer_id is null then raise exception 'sign_in_required'; end if;
  select b.owner_id into owner from businesses b where b.id = NEW.business_id and b.deleted_at is null;
  if not found then raise exception 'store_unavailable'; end if;
  if owner = NEW.customer_id then raise exception 'own_store'; end if;
  NEW.customer_name := left(nullif(trim(coalesce(NEW.customer_name,'')),''), 80);
  NEW.last_text := null; NEW.last_from := null; NEW.last_at := now(); NEW.created_at := now();
  NEW.customer_read_at := now(); NEW.store_read_at := null;
  return NEW;
end $$;
drop trigger if exists chat_thread_guard on public.chat_threads;
create trigger chat_thread_guard before insert on public.chat_threads
  for each row execute function public.chat_thread_guard();

create or replace function public.chat_message_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare t chat_threads; owner text;
begin
  NEW.sender_id := public.app_uid();
  if NEW.sender_id is null then raise exception 'sign_in_required'; end if;
  select * into t from chat_threads where id = NEW.thread_id;
  if not found then raise exception 'not_in_chat'; end if;
  select b.owner_id into owner from businesses b where b.id = t.business_id;
  if NEW.sender_id = t.customer_id then NEW.from_store := false;
  elsif NEW.sender_id = owner then NEW.from_store := true;
  else raise exception 'not_in_chat'; end if;
  if (select count(*) from chat_messages m where m.sender_id = NEW.sender_id and m.created_at > now() - interval '1 hour') >= 120 then
    raise exception 'too_many_messages';
  end if;
  NEW.body := left(trim(NEW.body), 2000);
  if NEW.item_id is not null and not exists (select 1 from items i where i.id = NEW.item_id and i.business_id = t.business_id) then
    NEW.item_id := null;
  end if;
  NEW.created_at := now();
  return NEW;
end $$;
drop trigger if exists chat_message_guard on public.chat_messages;
create trigger chat_message_guard before insert on public.chat_messages
  for each row execute function public.chat_message_guard();

-- After a message: the conversation's last line, the sender has read it, and a
-- push to the other side.
create or replace function public.chat_message_after() returns trigger
language plpgsql security definer set search_path = public as $$
declare t chat_threads; b businesses; who text; txt text := left(NEW.body, 140);
begin
  update chat_threads set last_text = left(NEW.body, 200), last_from = case when NEW.from_store then 'store' else 'customer' end,
    last_at = NEW.created_at,
    store_read_at = case when NEW.from_store then NEW.created_at else store_read_at end,
    customer_read_at = case when NEW.from_store then customer_read_at else NEW.created_at end
  where id = NEW.thread_id returning * into t;
  select * into b from businesses where id = t.business_id;
  begin
    if NEW.from_store then
      perform public.queue_push(t.customer_id, coalesce(b.name,'Store'), txt, '/?n=chat&t=' || t.id, 'chat_' || t.id);
    else
      who := coalesce(nullif(t.customer_name,''), 'A customer');
      perform public.queue_push(b.owner_id, who || ' · ' || coalesce(b.name,'your store'), txt, '/?n=chat&t=' || t.id, 'chat_' || t.id);
    end if;
  exception when others then null;   -- a push never stops a message
  end;
  return NEW;
end $$;
drop trigger if exists chat_message_after on public.chat_messages;
create trigger chat_message_after after insert on public.chat_messages
  for each row execute function public.chat_message_after();

-- Marks a conversation read for the side the signed-in person is on.
create or replace function public.chat_mark_read(p_thread text)
returns void language plpgsql security definer set search_path = public as $$
declare me text := public.app_uid();
begin
  if me is null then return; end if;
  update chat_threads set customer_read_at = now() where id = p_thread and customer_id = me;
  update chat_threads t set store_read_at = now() from businesses b
    where t.id = p_thread and b.id = t.business_id and b.owner_id = me;
end $$;
grant execute on function public.chat_mark_read(text) to anon, authenticated;
revoke all on function public.chat_in_thread(text) from public;
grant execute on function public.chat_in_thread(text) to anon, authenticated;

alter table public.chat_threads  enable row level security;
alter table public.chat_messages enable row level security;

drop policy if exists "chat threads read"    on public.chat_threads;
drop policy if exists "chat threads insert"  on public.chat_threads;
drop policy if exists "chat messages read"   on public.chat_messages;
drop policy if exists "chat messages insert" on public.chat_messages;
create policy "chat threads read" on public.chat_threads for select to anon, authenticated
  using (customer_id = public.app_uid()
      or exists (select 1 from businesses b where b.id = business_id and b.owner_id = public.app_uid())
      or public.is_admin());
create policy "chat threads insert" on public.chat_threads for insert to anon, authenticated
  with check (public.app_uid() is not null);
create policy "chat messages read" on public.chat_messages for select to anon, authenticated
  using (public.chat_in_thread(thread_id) or public.is_admin());
create policy "chat messages insert" on public.chat_messages for insert to anon, authenticated
  with check (public.chat_in_thread(thread_id));

grant select, insert on public.chat_threads  to anon, authenticated;
grant select, insert on public.chat_messages to anon, authenticated;
