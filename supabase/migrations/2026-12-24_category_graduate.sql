-- When the Super Admin approves a category idea, every item filed under
-- "Other" with that name (any store) moves to the new category, and every
-- store that ticked "Other" for that name gets the real category instead.
-- The app used to do this with direct updates, which RLS quietly refused for
-- the admin (no admin update policy on items / businesses).

create or replace function public.admin_move_category(p_name text) returns integer
language plpgsql security definer set search_path = public as $$
declare v_name text := btrim(coalesce(p_name,'')); v_items integer := 0;
begin
  if not public.is_admin() then raise exception 'not_admin'; end if;
  if v_name = '' or v_name ilike 'other' then raise exception 'bad_category'; end if;

  update public.items
     set category = v_name, category_other_name = null
   where category = 'Other'
     and lower(btrim(coalesce(category_other_name,''))) = lower(v_name);
  get diagnostics v_items = row_count;

  -- stores: swap "Other" for the new name in their comma list (no repeats)
  update public.businesses b
     set category = (
           select string_agg(c, ', ' order by first_pos)
             from (select case when btrim(x) = 'Other' then v_name else btrim(x) end as c, min(ord) as first_pos
                     from unnest(string_to_array(coalesce(b.category,''), ',')) with ordinality as t(x, ord)
                    where btrim(x) <> ''
                    group by 1) s),
         category_other_name = null
   where lower(btrim(coalesce(b.category_other_name,''))) = lower(v_name)
     and exists (select 1 from unnest(string_to_array(coalesce(b.category,''), ',')) x where btrim(x) = 'Other');

  return v_items;
end; $$;
revoke all on function public.admin_move_category(text) from public;
grant execute on function public.admin_move_category(text) to anon, authenticated;

-- Catch up on categories approved before this (e.g. Graphics Design).
do $$
declare r record;
begin
  for r in select name from public.custom_categories loop
    update public.items set category = r.name, category_other_name = null
     where category = 'Other' and lower(btrim(coalesce(category_other_name,''))) = lower(btrim(r.name));
    update public.businesses b
       set category = (
             select string_agg(c, ', ' order by first_pos)
               from (select case when btrim(x) = 'Other' then r.name else btrim(x) end as c, min(ord) as first_pos
                       from unnest(string_to_array(coalesce(b.category,''), ',')) with ordinality as t(x, ord)
                      where btrim(x) <> '' group by 1) s),
           category_other_name = null
     where lower(btrim(coalesce(b.category_other_name,''))) = lower(btrim(r.name))
       and exists (select 1 from unnest(string_to_array(coalesce(b.category,''), ',')) x where btrim(x) = 'Other');
  end loop;
end $$;
