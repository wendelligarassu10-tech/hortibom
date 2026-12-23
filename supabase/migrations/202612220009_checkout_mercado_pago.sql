-- HortiBom — checkout online Mercado Pago Orders API
-- Complementa 007/008. Não executar até revisar e testar em ambiente de desenvolvimento.

begin;

alter table public.customer_orders
  add column if not exists request_id uuid,
  add column if not exists mp_order_id text,
  add column if not exists checkout_url text,
  add column if not exists payment_status text not null default 'pending',
  add column if not exists paid_at timestamptz,
  add column if not exists expires_at timestamptz;

create unique index if not exists customer_orders_request_id_uidx
  on public.customer_orders(request_id) where request_id is not null;
create unique index if not exists customer_orders_mp_order_id_uidx
  on public.customer_orders(mp_order_id) where mp_order_id is not null;

alter table public.customer_orders drop constraint if exists customer_orders_payment_method_check;
alter table public.customer_orders add constraint customer_orders_payment_method_check
  check (payment_method in ('pix','dinheiro','cartao','online'));

alter table public.customer_orders drop constraint if exists customer_orders_status_check;
alter table public.customer_orders add constraint customer_orders_status_check
  check (status in ('aguardando_pagamento','recebido','confirmado','em_preparo','saiu_para_entrega','pronto_retirada','concluido','cancelado'));

alter table public.customer_orders drop constraint if exists customer_orders_payment_status_check;
alter table public.customer_orders add constraint customer_orders_payment_status_check
  check (payment_status in ('pending','approved','rejected','cancelled','expired'));

-- Substitui a função intermediária de retirada, que não serve para checkout online.
drop function if exists public.criar_pedido_cliente(uuid,text,text,text,jsonb);

create or replace function public.criar_pedido_checkout(
  p_request_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_delivery_type text,
  p_address text,
  p_address_complement text,
  p_neighborhood text,
  p_city text,
  p_customer_notes text,
  p_items jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order_id bigint;
  v_item jsonb;
  v_product_id bigint;
  v_quantity numeric(12,3);
  v_price numeric(12,2);
  v_stock numeric(12,3);
  v_name text;
  v_unit text;
  v_total numeric(12,2) := 0;
  v_items jsonb := '[]'::jsonb;
  v_existing public.customer_orders%rowtype;
begin
  if p_request_id is null then raise exception 'Identificador do pedido inválido.'; end if;
  if length(trim(coalesce(p_customer_name,''))) not between 2 and 120 then raise exception 'Nome inválido.'; end if;
  if length(trim(coalesce(p_customer_phone,''))) not between 8 and 30 then raise exception 'Telefone inválido.'; end if;
  if p_delivery_type not in ('entrega','retirada') then raise exception 'Tipo de entrega inválido.'; end if;
  if p_delivery_type = 'entrega' and length(trim(coalesce(p_address,''))) = 0 then raise exception 'Endereço obrigatório para entrega.'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 50 then raise exception 'Carrinho inválido.'; end if;

  select * into v_existing from public.customer_orders where request_id = p_request_id;
  if found then
    select coalesce(jsonb_agg(jsonb_build_object(
      'product_id',product_id,'product_name',product_name,'unit',unit,
      'quantity',quantity,'unit_price',unit_price,'subtotal',subtotal
    ) order by id),'[]'::jsonb)
    into v_items from public.customer_order_items where order_id=v_existing.id;
    return jsonb_build_object('order_id',v_existing.id,'total',v_existing.total,
      'checkout_url',v_existing.checkout_url,'mp_order_id',v_existing.mp_order_id,
      'payment_status',v_existing.payment_status,'items',v_items);
  end if;

  -- Validar, bloquear linhas e fotografar os preços vigentes.
  for v_item in select value from jsonb_array_elements(p_items) loop
    v_product_id := (v_item->>'product_id')::bigint;
    v_quantity := (v_item->>'quantity')::numeric;
    if v_product_id <= 0 or v_quantity <= 0 or v_quantity > 1000 then raise exception 'Item inválido.'; end if;
    select preco_venda, estoque, nome, unidade
      into v_price, v_stock, v_name, v_unit
      from public.products where id = v_product_id and ativo = true for update;
    if not found then raise exception 'Produto não encontrado ou inativo.'; end if;
    if v_stock < v_quantity then raise exception 'Estoque insuficiente para %.',v_name; end if;
    v_total := v_total + (v_price * v_quantity);
    v_items := v_items || jsonb_build_array(jsonb_build_object(
      'product_id',v_product_id,'product_name',v_name,'unit',v_unit,
      'quantity',v_quantity,'unit_price',v_price,'subtotal',v_price*v_quantity));
  end loop;

  insert into public.customer_orders(
    request_id,customer_name,customer_phone,delivery_type,address,address_complement,
    neighborhood,city,customer_notes,payment_method,status,payment_status,total
  ) values (
    p_request_id,trim(p_customer_name),trim(p_customer_phone),p_delivery_type,
    nullif(trim(coalesce(p_address,'')),''),nullif(trim(coalesce(p_address_complement,'')),''),
    nullif(trim(coalesce(p_neighborhood,'')),''),nullif(trim(coalesce(p_city,'')),''),
    nullif(trim(coalesce(p_customer_notes,'')),''),'online','aguardando_pagamento','pending',v_total
  ) returning id into v_order_id;

  insert into public.customer_order_items(order_id,product_id,product_name,unit,quantity,unit_price,subtotal)
  select v_order_id,
    (x->>'product_id')::bigint,x->>'product_name',x->>'unit',
    (x->>'quantity')::numeric,(x->>'unit_price')::numeric,(x->>'subtotal')::numeric
  from jsonb_array_elements(v_items) x;

  return jsonb_build_object('order_id',v_order_id,'total',v_total,'items',v_items,'payment_status','pending');
end;
$$;

create or replace function public.definir_checkout_mp(
  p_order_id bigint,
  p_mp_order_id text,
  p_checkout_url text
) returns void
language plpgsql security definer set search_path = public
as $$
begin
  update public.customer_orders
    set mp_order_id=p_mp_order_id, checkout_url=p_checkout_url
  where id=p_order_id and payment_status='pending' and mp_order_id is null;
  if not found then
    if exists(select 1 from public.customer_orders where id=p_order_id and mp_order_id=p_mp_order_id) then return; end if;
    raise exception 'Pedido não pode receber este checkout.';
  end if;
end;
$$;

create or replace function public.confirmar_pedido_mp_pago(
  p_order_id bigint,
  p_mp_order_id text,
  p_sale_payment text
) returns bigint
language plpgsql security definer set search_path = public
as $$
declare
  v_order public.customer_orders%rowtype;
  v_sale_id bigint;
  v_item record;
  v_stock numeric(12,3);
begin
  if p_sale_payment not in ('pix','dinheiro','cartao') then raise exception 'Forma de pagamento inválida.'; end if;
  select * into v_order from public.customer_orders where id=p_order_id for update;
  if not found then raise exception 'Pedido não encontrado.'; end if;
  if v_order.mp_order_id is distinct from p_mp_order_id then raise exception 'Referência de pagamento divergente.'; end if;
  if v_order.payment_status='approved' and v_order.sale_id is not null then return v_order.sale_id; end if;
  if v_order.payment_status <> 'pending' then raise exception 'Pedido não está aguardando pagamento.'; end if;

  -- Revalida o estoque no momento da confirmação; a transação inteira falha se faltar produto.
  for v_item in select product_id,quantity from public.customer_order_items
    where order_id=p_order_id and product_id is not null order by product_id
  loop
    select estoque into v_stock from public.products where id=v_item.product_id and ativo=true for update;
    if not found or v_stock < v_item.quantity then raise exception 'Estoque insuficiente para concluir o pedido.'; end if;
  end loop;

  insert into public.sales(created_by,total,pagamento,status)
  values(null,v_order.total,p_sale_payment,'confirmada') returning id into v_sale_id;

  for v_item in select product_id,quantity,unit_price,subtotal
    from public.customer_order_items where order_id=p_order_id and product_id is not null order by product_id
  loop
    insert into public.sale_items(sale_id,product_id,quantidade,preco_unitario,subtotal)
    values(v_sale_id,v_item.product_id,v_item.quantity,v_item.unit_price,v_item.subtotal);
    update public.products set estoque=estoque-v_item.quantity where id=v_item.product_id;
  end loop;

  update public.customer_orders
    set payment_status='approved',paid_at=now(),status='recebido',sale_id=v_sale_id
  where id=p_order_id;
  return v_sale_id;
end;
$$;

revoke all on function public.criar_pedido_checkout(uuid,text,text,text,text,text,text,text,text,jsonb) from public, anon, authenticated;
revoke all on function public.definir_checkout_mp(bigint,text,text) from public, anon, authenticated;
revoke all on function public.confirmar_pedido_mp_pago(bigint,text,text) from public, anon, authenticated;
grant execute on function public.criar_pedido_checkout(uuid,text,text,text,text,text,text,text,text,jsonb) to service_role;
grant execute on function public.definir_checkout_mp(bigint,text,text) to service_role;
grant execute on function public.confirmar_pedido_mp_pago(bigint,text,text) to service_role;

commit;
