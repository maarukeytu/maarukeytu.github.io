-- Super Admin starts a Live support conversation with a store (2026-12-24, the owner's ask:
-- "Superadmin must be able to msg the stores as live support").
-- The ticket belongs to the store's owner (so it shows in their Live support and they can reply),
-- the first message is from Viyafaari support. Only admins can call it.

-- 1. The ticket guard keeps user_id = whoever inserts, except inside admin_message_store().
create or replace function public.support_ticket_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if TG_OP = 'INSERT' then
    if coalesce(current_setting('app.admin_store_ticket', true), '') = '1' and public.is_admin() then
      -- admin_message_store() already set user_id / business_id / role
      NEW.status := 'open'; NEW.created_at := now(); NEW.updated_at := now();
      return NEW;
    end if;
    NEW.user_id := public.app_uid(); NEW.status := 'open'; NEW.created_at := now(); NEW.updated_at := now();
    if NEW.user_id is null then raise exception 'sign_in_required'; end if;
    if NEW.business_id is not null and not exists (select 1 from businesses b where b.id = NEW.business_id and b.owner_id = NEW.user_id) then
      NEW.business_id := null;
    end if;
  else
    NEW.user_id := OLD.user_id; NEW.created_at := OLD.created_at; NEW.business_id := OLD.business_id;
    NEW.order_id := OLD.order_id; NEW.booking_id := OLD.booking_id; NEW.topic := OLD.topic; NEW.role := OLD.role;
    if not (public.is_admin() or coalesce(auth.role(),'') = 'service_role') and NEW.status not in ('open','closed') then NEW.status := OLD.status; end if;
    NEW.updated_at := now();
  end if;
  return NEW;
end; $$;

-- 2. Start the conversation. Returns the ticket id.
create or replace function public.admin_message_store(p_business_id text, p_subject text, p_body text)
returns text language plpgsql security definer set search_path = public as $$
declare b record; tid text;
begin
  if not public.is_admin() then raise exception 'not_admin'; end if;
  select id, owner_id, name into b from businesses where id = p_business_id and deleted_at is null;
  if b.id is null then raise exception 'store_not_found'; end if;
  if b.owner_id is null then raise exception 'store_has_no_owner'; end if;
  if coalesce(trim(p_subject), '') = '' or length(trim(p_subject)) > 120 then raise exception 'bad_subject'; end if;
  if coalesce(trim(p_body), '') = '' or length(p_body) > 4000 then raise exception 'bad_message'; end if;
  tid := 'tk_adm_' || substr(md5(random()::text || clock_timestamp()::text), 1, 12);
  perform set_config('app.admin_store_ticket', '1', true);
  insert into support_tickets (id, user_id, user_email, role, business_id, topic, subject)
    values (tid, b.owner_id, (select email from user_profiles where user_id = b.owner_id limit 1), 'business', b.id, 'other', trim(p_subject));
  perform set_config('app.admin_store_ticket', '', true);
  -- the message guard marks it from_admin (the sender is an admin who doesn't own the ticket)
  insert into support_messages (id, ticket_id, body) values ('sm_adm_' || substr(md5(random()::text || clock_timestamp()::text), 1, 12), tid, p_body);
  return tid;
end; $$;
revoke all on function public.admin_message_store(text, text, text) from public;
grant execute on function public.admin_message_store(text, text, text) to anon, authenticated;

-- 3. The push for the first message says it's a new message, not a reply.
create or replace function public.push_on_support()
returns trigger language plpgsql security definer set search_path = public as $$
declare who text; subj text; n int;
begin
  begin
    if new.from_admin then
      select t.user_id, t.subject into who, subj from support_tickets t where t.id = new.ticket_id;
      select count(*) into n from support_messages m where m.ticket_id = new.ticket_id;
      perform queue_push(who, case when n <= 1 then 'Viyafaari support: ' || coalesce(subj, 'new message') else 'Live support replied' end,
        coalesce(new.body, ''), '/?n=support', 'sup_' || new.ticket_id);
    end if;
  exception when others then
    raise warning 'push_on_support: %', sqlerrm;
  end;
  return null;
end $$;
