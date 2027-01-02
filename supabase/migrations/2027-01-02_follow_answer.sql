-- Store follow question (2027-01-02, the owner's ask: Lush Lingeries asks the people
-- who follow it for their Instagram username, to enter its giveaway).
-- 1. store_follows.answer: what the follower typed in the popup (up to 120 characters).
--    The follower may change their own answer; nothing else on the row can be updated.
-- 2. store_follow_answers(p_business_id): the store's owner (or an admin) reads every
--    follower of the store with their answer, name, phone and email.
-- 3. Lush Lingeries gets its question switched on.
-- The question itself lives in businesses.storefront.followAsk = {on, heading},
-- which the store saves from Store settings -> Question for followers.

alter table public.store_follows add column if not exists answer text;
do $$ begin
  alter table public.store_follows add constraint store_follows_answer_len check (answer is null or char_length(answer) <= 120);
exception when duplicate_object then null; end $$;

drop policy if exists "follows own update" on public.store_follows;
create policy "follows own update" on public.store_follows for update
  using (user_id = public.app_uid()) with check (user_id = public.app_uid());
grant update (answer) on public.store_follows to anon, authenticated;

create or replace function public.store_follow_answers(p_business_id text)
returns table (user_id text, answer text, created_at timestamptz, name text, phone text, email text)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if public.app_uid() is null or not (
       public.is_admin()
       or exists (select 1 from businesses b where b.id = p_business_id and b.owner_id = public.app_uid())
  ) then
    raise exception 'not_allowed';
  end if;
  return query
    select f.user_id, f.answer, f.created_at, up.name, up.phone, up.email
    from store_follows f
    left join user_profiles up on up.user_id = f.user_id
    where f.business_id = p_business_id
    order by f.created_at desc;
end $$;
revoke all on function public.store_follow_answers(text) from public;
grant execute on function public.store_follow_answers(text) to anon, authenticated;

-- Lush Lingeries: ask for the Instagram username (the store can change or switch it off).
update public.businesses
   set storefront = coalesce(storefront, '{}'::jsonb)
                    || jsonb_build_object('followAsk', jsonb_build_object('on', true, 'heading', 'Instagram username to enter giveaway'))
 where id = 'biz_xi47mf6';
