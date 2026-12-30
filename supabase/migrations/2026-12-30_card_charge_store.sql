-- The store pays BML's 2.5% card charge on card orders (2026-12-30, the owner's ask:
-- "Store pays the 2.5% card charge"). A card order now owes its store the total minus
-- Viyafaari's 1.5% (platform_fee_due) minus 2.5% of the total: MVR 96 from MVR 100.
create or replace function public.admin_payouts_due()
returns table (business_id text, name text, account_name text, account_number text, amount numeric, orders int, order_ids text[])
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  return query
    select b.id, b.name, b.account_name, b.account_number,
           round(sum(greatest(0, coalesce(o.total, 0) - coalesce(o.platform_fee_due, 0) - round(coalesce(o.total, 0) * 0.025, 2))), 2),
           count(*)::int, array_agg(o.id order by o.created_at)
    from orders o join businesses b on b.id = o.business_id
    where o.payment_method = 'bml'
      and o.payment_status in ('paid', 'settled')
      and o.status not in ('declined', 'cancelled')
      and o.payout_batch_id is null and o.paid_out_at is null
    group by b.id, b.name, b.account_name, b.account_number
    having sum(greatest(0, coalesce(o.total, 0) - coalesce(o.platform_fee_due, 0) - round(coalesce(o.total, 0) * 0.025, 2))) > 0
    order by 5 desc;
end;
$$;
grant execute on function public.admin_payouts_due() to anon, authenticated;
