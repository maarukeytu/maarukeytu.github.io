-- Store payouts by BML bulk transfer (2026-12-30, the owner's ask: "Batch file can be
-- automatically generated in the superadmin panel").
--
-- Card payments through Viyafaari's own BML gateway (payment_method 'bml') land in
-- WORLDIVES PVT LTD's account. Each paid order then owes its store the total minus any
-- Viyafaari fee. The Super Admin makes a batch (admin_create_payout_batch): every owed
-- order goes into it at once, so the same order is never paid twice, and the app
-- downloads the batch as a BML bulk payment file. Once BML has run the transfer the admin
-- marks it paid (admin_mark_payout_batch_paid) and the stores see the date.

alter table public.orders add column if not exists payout_batch_id text;
alter table public.orders add column if not exists paid_out_at timestamptz;

create table if not exists public.store_payout_batches (
  id text primary key,
  created_at timestamptz not null default now(),
  created_by text,
  status text not null default 'ready' check (status in ('ready', 'paid', 'cancelled')),
  paid_at timestamptz,
  total numeric not null default 0,
  stores int not null default 0,
  lines jsonb not null default '[]'::jsonb   -- [{business_id, name, account_name, account_number, amount, orders:[ids]}]
);
alter table public.store_payout_batches enable row level security;
drop policy if exists "admin read payout batches" on public.store_payout_batches;
create policy "admin read payout batches" on public.store_payout_batches for select using (public.is_admin());

-- What each store is owed right now (admins only).
create or replace function public.admin_payouts_due()
returns table (business_id text, name text, account_name text, account_number text, amount numeric, orders int, order_ids text[])
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  return query
    select b.id, b.name, b.account_name, b.account_number,
           round(sum(greatest(0, coalesce(o.total, 0) - coalesce(o.platform_fee_due, 0))), 2),
           count(*)::int, array_agg(o.id order by o.created_at)
    from orders o join businesses b on b.id = o.business_id
    where o.payment_method = 'bml'
      and o.payment_status in ('paid', 'settled')
      and o.status not in ('declined', 'cancelled')
      and o.payout_batch_id is null and o.paid_out_at is null
    group by b.id, b.name, b.account_name, b.account_number
    having sum(greatest(0, coalesce(o.total, 0) - coalesce(o.platform_fee_due, 0))) > 0
    order by 5 desc;
end;
$$;
grant execute on function public.admin_payouts_due() to anon, authenticated;

-- Put every owed order of stores that have a bank account into one new batch.
create or replace function public.admin_create_payout_batch()
returns setof public.store_payout_batches
language plpgsql security definer set search_path = public as $$
declare v_id text; v_lines jsonb; v_total numeric; v_n int;
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  perform pg_advisory_xact_lock(hashtext('store_payout_batch'));
  select coalesce(jsonb_agg(jsonb_build_object('business_id', d.business_id, 'name', d.name,
           'account_name', d.account_name, 'account_number', d.account_number,
           'amount', d.amount, 'orders', to_jsonb(d.order_ids)) order by d.amount desc), '[]'::jsonb),
         coalesce(sum(d.amount), 0), count(*)
    into v_lines, v_total, v_n
    from public.admin_payouts_due() d
   where coalesce(trim(d.account_number), '') <> '';
  if v_n = 0 then raise exception 'nothing_to_pay' using errcode = 'P0001'; end if;
  v_id := 'pb_' || to_char(now() at time zone 'Indian/Maldives', 'YYMMDD_HH24MI') || '_' || substr(md5(random()::text), 1, 4);
  insert into store_payout_batches (id, created_by, total, stores, lines)
  values (v_id, public.app_uid(), v_total, v_n, v_lines);
  update orders o set payout_batch_id = v_id
   where o.id in (select jsonb_array_elements_text(l->'orders') from jsonb_array_elements(v_lines) l);
  return query select * from store_payout_batches where id = v_id;
end;
$$;
grant execute on function public.admin_create_payout_batch() to anon, authenticated;

-- BML has run the transfer: the orders count as paid out.
create or replace function public.admin_mark_payout_batch_paid(p_batch_id text)
returns setof public.store_payout_batches
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  update orders set paid_out_at = now() where payout_batch_id = p_batch_id and paid_out_at is null;
  return query update store_payout_batches set status = 'paid', paid_at = now()
                where id = p_batch_id and status = 'ready' returning *;
end;
$$;
grant execute on function public.admin_mark_payout_batch_paid(text) to anon, authenticated;

-- A batch that was never sent: its orders go back to owed.
create or replace function public.admin_cancel_payout_batch(p_batch_id text)
returns setof public.store_payout_batches
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  update orders set payout_batch_id = null where payout_batch_id = p_batch_id and paid_out_at is null;
  return query update store_payout_batches set status = 'cancelled'
                where id = p_batch_id and status = 'ready' returning *;
end;
$$;
grant execute on function public.admin_cancel_payout_batch(text) to anon, authenticated;
