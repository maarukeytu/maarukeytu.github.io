-- One store per account (2026-12-14, the owner's ask: "Each mobile number and
-- email can create 1 store, except my own account").
-- Accounts are already one per mobile number and one per email, so this is one
-- live store (kind 'store', not deleted) per owner. Personal seller profiles
-- don't count. Accounts in store_limit_exempt may have more (the owner's).
-- Existing stores are never touched; deleting a store frees the place.

create table if not exists public.store_limit_exempt (
  user_id text primary key,
  added_at timestamptz not null default now()
);
alter table public.store_limit_exempt enable row level security;   -- no policies: functions only
revoke all on public.store_limit_exempt from anon, authenticated;

insert into public.store_limit_exempt(user_id)
  select user_id from public.user_profiles where lower(email) = lower('owner@example.com')   -- the owner's email (kept out of the repo; already applied live)
  on conflict do nothing;

-- Can the signed-in person open a(nother) store?
create or replace function public.can_open_store()
returns boolean language sql stable security definer set search_path = public as $$
  select app_uid() is not null and (
    exists (select 1 from store_limit_exempt where user_id = app_uid())
    or not exists (select 1 from businesses where owner_id = app_uid() and deleted_at is null and coalesce(kind,'store') = 'store')
  );
$$;
revoke all on function public.can_open_store() from public;
grant execute on function public.can_open_store() to anon, authenticated;

-- Saves come as upserts, which run BEFORE INSERT even for an existing row, so
-- only another live store of the same owner counts. SQL run directly on the
-- database (no app_uid) is let through.
create or replace function public.businesses_one_store()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if app_uid() is null or new.deleted_at is not null or coalesce(new.kind,'store') <> 'store' then return new; end if;
  if exists (select 1 from store_limit_exempt where user_id = new.owner_id) then return new; end if;
  if exists (select 1 from businesses where owner_id = new.owner_id and id <> new.id and deleted_at is null and coalesce(kind,'store') = 'store') then
    raise exception 'one_store_only';
  end if;
  return new;
end $$;

drop trigger if exists businesses_one_store on public.businesses;
create trigger businesses_one_store before insert or update of kind, owner_id, deleted_at on public.businesses
  for each row execute function public.businesses_one_store();
