-- A venda baixa o saldo, mas não entrava no movimento. O estoque parecia uma unidade a menos.
-- Cada venda passa a gravar a saída, e o cancelamento grava a entrada de volta.

create or replace function public.consume_stock_lots(p_product_id uuid, p_quantity integer)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_left integer := p_quantity;
  r record;
  v_take integer;
begin
  if p_quantity is null or p_quantity <= 0 then
    return;
  end if;

  for r in
    select id, quantity_remaining
    from public.stock_lots
    where product_id = p_product_id and quantity_remaining > 0
    order by expires_on nulls last, received_on, created_at
    for update
  loop
    exit when v_left <= 0;
    v_take := least(r.quantity_remaining, v_left);
    update public.stock_lots set quantity_remaining = quantity_remaining - v_take where id = r.id;
    v_left := v_left - v_take;
  end loop;

  if v_left > 0 then
    raise exception 'Estoque insuficiente para um ou mais produtos';
  end if;
end;
$$;

create or replace function public.receive_stock_lot(
  p_product_id uuid,
  p_quantity integer,
  p_unit_cost integer,
  p_received_on date,
  p_expires_on date,
  p_supplier text,
  p_note text,
  p_reason text
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_stock integer;
  v_avg integer;
  v_new_avg integer;
  v_lot_id uuid;
begin
  if p_quantity is null or p_quantity <= 0 then
    raise exception 'Quantidade inválida';
  end if;
  if p_unit_cost is null or p_unit_cost < 0 then
    raise exception 'Custo inválido';
  end if;
  if p_expires_on is not null and p_received_on is not null and p_expires_on < p_received_on then
    raise exception 'A validade não pode ser anterior à entrada';
  end if;

  select stock_quantity, avg_cost_cents into v_stock, v_avg
  from public.products
  where id = p_product_id
  for update;

  if not found then
    raise exception 'Produto não encontrado';
  end if;

  v_new_avg := round(((v_stock * v_avg) + (p_quantity * p_unit_cost))::numeric / (v_stock + p_quantity))::integer;

  perform set_config('snack.allow_stock', 'on', true);
  update public.products
  set stock_quantity = stock_quantity + p_quantity,
      avg_cost_cents = v_new_avg,
      cost_price_cents = p_unit_cost
  where id = p_product_id;

  insert into public.stock_lots (
    product_id, quantity_initial, quantity_remaining, unit_cost_cents, received_on, expires_on, supplier, note, created_by
  ) values (
    p_product_id, p_quantity, p_quantity, p_unit_cost, coalesce(p_received_on, current_date), p_expires_on,
    nullif(trim(coalesce(p_supplier, '')), ''),
    nullif(trim(coalesce(p_note, '')), ''),
    auth.uid()
  ) returning id into v_lot_id;

  if current_setting('snack.skip_stock_movement', true) is distinct from 'on' then
    insert into public.stock_movements (
      product_id, lot_id, direction, quantity, unit_cost_cents, total_cost_cents,
      received_on, expires_on, supplier, reason, note, avg_cost_cents_after, created_by
    ) values (
      p_product_id, v_lot_id, 'entrada', p_quantity, p_unit_cost, p_unit_cost * p_quantity,
      coalesce(p_received_on, current_date), p_expires_on,
      nullif(trim(coalesce(p_supplier, '')), ''),
      nullif(trim(coalesce(p_reason, '')), ''),
      nullif(trim(coalesce(p_note, '')), ''),
      v_new_avg,
      auth.uid()
    );
  end if;

  return v_lot_id;
end;
$$;

create or replace function public.restore_stock_lots(p_product_id uuid, p_quantity integer)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_left integer := p_quantity;
  v_room integer;
  v_take integer;
  v_cost integer;
  r record;
begin
  if p_quantity is null or p_quantity <= 0 then
    return;
  end if;

  perform 1 from public.products where id = p_product_id for update;

  for r in
    select id, quantity_initial, quantity_remaining
    from public.stock_lots
    where product_id = p_product_id
      and quantity_remaining < quantity_initial
    order by expires_on desc nulls first, received_on desc, created_at desc
    for update
  loop
    exit when v_left <= 0;
    v_room := r.quantity_initial - r.quantity_remaining;
    v_take := least(v_room, v_left);
    update public.stock_lots
    set quantity_remaining = quantity_remaining + v_take
    where id = r.id;
    v_left := v_left - v_take;
  end loop;

  if v_left > 0 then
    select avg_cost_cents into v_cost from public.products where id = p_product_id;
    perform set_config('snack.skip_stock_movement', 'on', true);
    perform public.receive_stock_lot(
      p_product_id,
      v_left,
      coalesce(v_cost, 0),
      current_date,
      null,
      null,
      null,
      'estorno de venda'
    );
    perform set_config('snack.skip_stock_movement', 'off', true);
  end if;

  perform public.refresh_product_from_lots(p_product_id);
end;
$$;

create or replace function public.tape_stock()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_name text;
begin
  if new.reason in ('venda', 'estorno de venda') then
    return new;
  end if;
  select name into v_name from public.products where id = new.product_id;
  insert into public.audit_tape (module, summary, created_by)
  values (
    'compras_estoque',
    case when new.direction = 'entrada' then 'Entrada' else 'Saída' end
      || ' de estoque · ' || coalesce(v_name, 'produto') || ' · ' || new.quantity || ' un',
    new.created_by
  );
  return new;
end;
$$;

create or replace function public.record_sale_stock_move()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_product uuid;
  v_qty integer;
  v_combo boolean;
  v_sale uuid;
  v_when timestamptz;
  v_user uuid;
  v_reason text;
  v_direction text;
  r record;
begin
  if tg_op = 'INSERT' then
    v_product := new.product_id;
    v_qty := new.quantity;
    v_sale := new.sale_id;
    v_reason := 'venda';
    v_direction := 'saida';
  else
    v_product := old.product_id;
    v_qty := old.quantity;
    v_sale := old.sale_id;
    v_reason := 'estorno de venda';
    v_direction := 'entrada';
  end if;

  if v_product is null or v_qty is null or v_qty <= 0 then
    return coalesce(new, old);
  end if;

  select s.created_at, s.created_by into v_when, v_user
  from public.sales s
  where s.id = v_sale;
  v_when := coalesce(v_when, now());

  select is_combo into v_combo from public.products where id = v_product;

  if coalesce(v_combo, false) then
    for r in
      select product_id, quantity
      from public.product_components
      where combo_id = v_product
    loop
      insert into public.stock_movements (
        product_id, direction, quantity, unit_cost_cents, total_cost_cents,
        reason, avg_cost_cents_after, created_by, created_at
      )
      select
        part.id,
        v_direction,
        r.quantity * v_qty,
        part.avg_cost_cents,
        part.avg_cost_cents * r.quantity * v_qty,
        v_reason,
        part.avg_cost_cents,
        v_user,
        v_when
      from public.products part
      where part.id = r.product_id;
    end loop;
  else
    insert into public.stock_movements (
      product_id, direction, quantity, unit_cost_cents, total_cost_cents,
      reason, avg_cost_cents_after, created_by, created_at
    )
    select
      p.id,
      v_direction,
      v_qty,
      p.avg_cost_cents,
      p.avg_cost_cents * v_qty,
      v_reason,
      p.avg_cost_cents,
      v_user,
      v_when
    from public.products p
    where p.id = v_product;
  end if;

  return coalesce(new, old);
end;
$$;

drop trigger if exists sale_items_stock_move on public.sale_items;
create trigger sale_items_stock_move
after insert or delete on public.sale_items
for each row execute function public.record_sale_stock_move();

do $$
begin
  if exists (select 1 from public.stock_movements where reason = 'venda') then
    return;
  end if;

  insert into public.stock_movements (
    product_id, direction, quantity, unit_cost_cents, total_cost_cents,
    reason, avg_cost_cents_after, created_by, created_at, tenant_id
  )
  select
    p.id,
    'saida',
    si.quantity,
    p.avg_cost_cents,
    p.avg_cost_cents * si.quantity,
    'venda',
    p.avg_cost_cents,
    s.created_by,
    s.created_at,
    p.tenant_id
  from public.sale_items si
  join public.sales s on s.id = si.sale_id
  join public.products p on p.id = si.product_id and not p.is_combo;

  insert into public.stock_movements (
    product_id, direction, quantity, unit_cost_cents, total_cost_cents,
    reason, avg_cost_cents_after, created_by, created_at, tenant_id
  )
  select
    part.id,
    'saida',
    si.quantity * c.quantity,
    part.avg_cost_cents,
    part.avg_cost_cents * si.quantity * c.quantity,
    'venda',
    part.avg_cost_cents,
    s.created_by,
    s.created_at,
    part.tenant_id
  from public.sale_items si
  join public.sales s on s.id = si.sale_id
  join public.products combo on combo.id = si.product_id and combo.is_combo
  join public.product_components c on c.combo_id = combo.id
  join public.products part on part.id = c.product_id;
end $$;
