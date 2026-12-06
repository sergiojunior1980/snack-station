-- O cancelamento deixa de apagar a venda. Ela fica no histórico, marcada, e sai do caixa e dos relatórios.

alter table public.sales add column if not exists cancelled_at timestamptz;
alter table public.sales add column if not exists cancelled_by uuid references auth.users (id);

create or replace function public.cancel_sale(p_sale_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  r record;
  c record;
  v_combo boolean;
  v_items text;
  v_pays text;
  v_cancelled timestamptz;
begin
  if auth.uid() is null then
    raise exception 'Não autenticado';
  end if;

  select cancelled_at into v_cancelled
  from public.sales
  where id = p_sale_id and tenant_id = public.current_tenant()
  for update;
  if not found then
    raise exception 'Venda não encontrada';
  end if;
  if v_cancelled is not null then
    raise exception 'Esta venda já foi cancelada';
  end if;

  for r in
    select product_id, quantity
    from public.sale_items
    where sale_id = p_sale_id
  loop
    select is_combo into v_combo from public.products where id = r.product_id;
    if coalesce(v_combo, false) then
      if not exists (select 1 from public.product_components where combo_id = r.product_id) then
        raise exception 'Não dá para devolver o estoque deste combo';
      end if;
      for c in
        select product_id, quantity from public.product_components where combo_id = r.product_id
      loop
        perform public.restore_stock_lots(c.product_id, r.quantity * c.quantity);
      end loop;
    elsif r.product_id is not null then
      perform public.restore_stock_lots(r.product_id, r.quantity);
    end if;
  end loop;

  insert into public.stock_movements (
    product_id, direction, quantity, unit_cost_cents, total_cost_cents,
    reason, avg_cost_cents_after, created_by
  )
  select
    part.id,
    'entrada',
    n.qty,
    part.avg_cost_cents,
    part.avg_cost_cents * n.qty,
    'estorno de venda',
    part.avg_cost_cents,
    auth.uid()
  from (
    select si.product_id, sum(si.quantity)::integer as qty
    from public.sale_items si
    join public.products p on p.id = si.product_id and not coalesce(p.is_combo, false)
    where si.sale_id = p_sale_id
    group by si.product_id
    union all
    select c.product_id, sum(si.quantity * c.quantity)::integer
    from public.sale_items si
    join public.products combo on combo.id = si.product_id and combo.is_combo
    join public.product_components c on c.combo_id = si.product_id
    where si.sale_id = p_sale_id
    group by c.product_id
  ) n
  join public.products part on part.id = n.product_id
  where n.qty > 0;

  select coalesce(string_agg(si.quantity::text || '× ' || si.product_name, ', ' order by si.product_name), 'sem itens')
    into v_items
  from public.sale_items si
  where si.sale_id = p_sale_id;

  select coalesce(string_agg(
    coalesce(m.name, sp.payment_method) || ' R$ ' || replace(trim(to_char(sp.amount_cents / 100.0, 'FM999990.00')), '.', ','),
    ' + ' order by sp.payment_method
  ), '')
    into v_pays
  from public.sale_payments sp
  left join public.payment_methods m on m.tenant_id = public.current_tenant() and m.id = sp.payment_method and m.kind = 'recebimento'
  where sp.sale_id = p_sale_id;

  update public.sales
  set cancelled_at = now(),
      cancelled_by = auth.uid()
  where id = p_sale_id;

  perform public.append_tape(
    'caixa_vendas',
    'Venda cancelada: ' || v_items || case when v_pays = '' then '' else ' · ' || v_pays end
  );
end;
$$;

create or replace function public.account_balance()
returns integer
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_shop uuid := public.current_tenant();
  v_open integer;
  v_sales integer;
  v_in integer;
  v_out integer;
  v_purchases integer;
begin
  if v_shop is null or not public.is_admin() then return 0; end if;
  select coalesce(sum(opening_cents), 0) into v_open
  from public.cash_sessions where tenant_id = v_shop;
  select coalesce(sum(sp.amount_cents), 0) into v_sales
  from public.sale_payments sp
  join public.sales s on s.id = sp.sale_id
  join public.payment_methods m
    on m.tenant_id = s.tenant_id and m.id = sp.payment_method and m.kind = 'recebimento' and m.counts_as_cash
  where s.tenant_id = v_shop and s.cancelled_at is null;
  select coalesce(sum(amount_cents) filter (where kind = 'entrada'), 0),
         coalesce(sum(amount_cents) filter (where kind = 'retirada'), 0)
    into v_in, v_out
  from public.cash_movements
  where tenant_id = v_shop;
  select coalesce(sum(p.total_cents), 0) into v_purchases
  from public.purchases p
  join public.payment_methods m
    on m.tenant_id = p.tenant_id and m.id = p.payment_method and m.kind = 'pagamento' and m.settles_balance
  where p.tenant_id = v_shop;
  return v_open + v_sales + v_in - v_out - v_purchases;
end;
$$;

create or replace function public.cash_expected(p_session_id uuid)
returns integer
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_shop uuid := public.current_tenant();
  v_open integer;
  v_from timestamptz;
  v_to timestamptz;
  v_sales integer;
  v_in integer;
  v_out integer;
  v_purchases integer;
begin
  if auth.uid() is null or v_shop is null then
    return 0;
  end if;

  select opening_cents, opened_at, coalesce(closed_at, now())
    into v_open, v_from, v_to
  from public.cash_sessions
  where id = p_session_id and tenant_id = v_shop;
  if v_from is null then return 0; end if;

  select coalesce(sum(sp.amount_cents), 0) into v_sales
  from public.sale_payments sp
  join public.sales s on s.id = sp.sale_id
  join public.payment_methods m
    on m.tenant_id = s.tenant_id and m.id = sp.payment_method and m.kind = 'recebimento' and m.counts_as_cash
  where s.tenant_id = v_shop
    and s.cancelled_at is null
    and s.created_at >= v_from
    and s.created_at < v_to;

  select coalesce(sum(amount_cents) filter (where kind = 'entrada'), 0),
         coalesce(sum(amount_cents) filter (where kind = 'retirada'), 0)
    into v_in, v_out
  from public.cash_movements
  where tenant_id = v_shop and created_at >= v_from and created_at < v_to;

  select coalesce(sum(p.total_cents), 0) into v_purchases
  from public.purchases p
  join public.payment_methods m
    on m.tenant_id = p.tenant_id and m.id = p.payment_method and m.kind = 'pagamento' and m.settles_balance
  where p.tenant_id = v_shop and p.created_at >= v_from and p.created_at < v_to;

  return v_open + v_sales + v_in - v_out - v_purchases;
end;
$$;

create or replace function public.revenue_series(
  p_from timestamptz,
  p_to timestamptz,
  p_grain text
)
returns table (bucket date, total_cents bigint, sale_count bigint)
language plpgsql
stable
security invoker
set search_path = public
as $$
begin
  if not public.is_admin() then
    return;
  end if;
  if p_grain not in ('day', 'week', 'month') then
    raise exception 'Período inválido';
  end if;

  return query execute format(
    $q$
      select
        (date_trunc(%L, s.created_at at time zone 'America/Sao_Paulo'))::date as bucket,
        coalesce(sum(s.total_cents), 0)::bigint as total_cents,
        count(*)::bigint as sale_count
      from public.sales s
      where s.created_at >= $1 and s.created_at < $2
        and s.cancelled_at is null
      group by 1
      order by 1
    $q$,
    p_grain
  ) using p_from, p_to;
end;
$$;

create or replace function public.top_products(
  p_from timestamptz,
  p_to timestamptz,
  p_limit integer default 10
)
returns table (
  product_id uuid,
  product_name text,
  quantity bigint,
  total_cents bigint
)
language sql
stable
security invoker
set search_path = public
as $$
  select
    si.product_id,
    si.product_name,
    sum(si.quantity)::bigint as quantity,
    sum(si.total_cents)::bigint as total_cents
  from public.sale_items si
  join public.sales s on s.id = si.sale_id
  where s.created_at >= p_from and s.created_at < p_to
    and s.cancelled_at is null
  group by si.product_id, si.product_name
  order by quantity desc, total_cents desc
  limit greatest(p_limit, 1);
$$;

create or replace function public.unsold_products(
  p_from timestamptz,
  p_to timestamptz
)
returns table (
  product_id uuid,
  product_name text,
  category text,
  stock_quantity integer
)
language sql
stable
security invoker
set search_path = public
as $$
  select p.id, p.name, p.category, p.stock_quantity
  from public.products p
  where p.active
    and not exists (
      select 1
      from public.sale_items si
      join public.sales s on s.id = si.sale_id
      where si.product_id = p.id
        and s.cancelled_at is null
        and s.created_at >= p_from
        and s.created_at < p_to
    )
  order by p.name;
$$;
