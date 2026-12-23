-- HortiBom — reserva de estoque e frete do checkout online
-- Não executar em produção antes de testar no projeto de desenvolvimento.

begin;

alter table public.products
  add column if not exists estoque_reservado numeric(12,3) not null default 0;
alter table public.customer_orders
  add column if not exists delivery_fee numeric(12,2) not null default 0;

-- Libera uma reserva apenas uma vez, enquanto o pedido ainda aguarda pagamento.
create or replace function public.liberar_reserva_pedido(
  p_order_id bigint,
  p_final_status text default 'cancelled'
) returns boolean
language plpgsql security definer set search_path = public
as $$
declare
  v_order public.customer_orders%rowtype;
  v_item record;
begin
  if p_final_status not in ('cancelled','expired','rejected') then
    raise exception 'Estado final inválido.';
  end if;
  select * into v_order from public.customer_orders where id=p_order_id for update;
  if not found or v_order.payment_status <> 'pending' then return false; end if;

  for v_item in
    select product_id, sum(quantity) as quantity
    from public.customer_order_items
    where order_id=p_order_id and product_id is not null
    group by product_id order by product_id
  loop
    update public.products
      set estoque_reservado=greatest(0,estoque_reservado-v_item.quantity)
    where id=v_item.product_id;
  end loop;

  update public.customer_orders
    set payment_status=p_final_status, status='cancelado'
  where id=p_order_id and payment_status='pending';
  return true;
end;
$$;

-- Libera reservas vencidas sempre que um novo checkout é iniciado.
create or replace function public.liberar_pedidos_checkout_vencidos()
returns integer
language plpgsql security definer set search_path = public
as $$
declare
  v_id bigint;
  v_count integer := 0;
begin
  for v_id in
    select id from public.customer_orders
    where payment_status='pending' and expires_at is not null and expires_at <= now()
    order by id
    for update skip locked
  loop
    if public.liberar_reserva_pedido(v_id,'expired') then v_count:=v_count+1; end if;
  end loop;
  return v_count;
end;
$$;

-- Recria a função de criação: reserva estoque de forma atômica e calcula frete no servidor.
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
language plpgsql security definer set search_path = public
as $$
declare
  v_order_id bigint;
  v_item jsonb;
  v_product_id bigint;
  v_quantity numeric(12,3);
  v_price numeric(12,2);
  v_stock numeric(12,3);
  v_reserved numeric(12,3);
  v_name text;
  v_unit text;
  v_subtotal numeric(12,2) := 0;
  v_delivery_fee numeric(12,2) := 0;
  v_total numeric(12,2) := 0;
  v_items jsonb := '[]'::jsonb;
  v_existing public.customer_orders%rowtype;
begin
  perform public.liberar_pedidos_checkout_vencidos();
  if p_request_id is null then raise exception 'Identificador do pedido inválido.'; end if;
  if length(trim(coalesce(p_customer_name,''))) not between 2 and 120 then raise exception 'Nome inválido.'; end if;
  if length(trim(coalesce(p_customer_phone,''))) not between 8 and 30 then raise exception 'Telefone inválido.'; end if;
  if p_delivery_type not in ('entrega','retirada') then raise exception 'Tipo de entrega inválido.'; end if;
  if p_delivery_type='entrega' and length(trim(coalesce(p_address,'')))=0 then raise exception 'Endereço obrigatório para entrega.'; end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items) not between 1 and 50 then raise exception 'Carrinho inválido.'; end if;

  select * into v_existing from public.customer_orders where request_id=p_request_id for update;
  if found then
    select coalesce(jsonb_agg(jsonb_build_object(
      'product_id',product_id,'product_name',product_name,'unit',unit,
      'quantity',quantity,'unit_price',unit_price,'subtotal',subtotal
    ) order by id),'[]'::jsonb)
    into v_items from public.customer_order_items where order_id=v_existing.id;
    return jsonb_build_object('order_id',v_existing.id,'subtotal',v_existing.total-v_existing.delivery_fee,
      'delivery_fee',v_existing.delivery_fee,'total',v_existing.total,
      'checkout_url',v_existing.checkout_url,'mp_order_id',v_existing.mp_order_id,
      'payment_status',v_existing.payment_status,'expires_at',v_existing.expires_at,'items',v_items);
  end if;

  -- Consolidar linhas duplicadas e bloquear produtos em ordem estável para evitar deadlocks.
  for v_item in
    select jsonb_build_object('product_id',x.product_id,'quantity',sum(x.quantity)) as value
    from (
      select (value->>'product_id')::bigint product_id,(value->>'quantity')::numeric quantity
      from jsonb_array_elements(p_items)
    ) x
    group by x.product_id order by x.product_id
  loop
    v_product_id:=(v_item.value->>'product_id')::bigint;
    v_quantity:=(v_item.value->>'quantity')::numeric;
    if v_product_id<=0 or v_quantity<=0 or v_quantity>1000 then raise exception 'Item inválido.'; end if;
    select preco_venda,estoque,estoque_reservado,nome,unidade
      into v_price,v_stock,v_reserved,v_name,v_unit
    from public.products where id=v_product_id and ativo=true for update;
    if not found then raise exception 'Produto não encontrado ou inativo.'; end if;
    if v_stock-coalesce(v_reserved,0)<v_quantity then raise exception 'Estoque insuficiente para %.',v_name; end if;
    v_subtotal:=v_subtotal+(v_price*v_quantity);
    v_items:=v_items||jsonb_build_array(jsonb_build_object(
      'product_id',v_product_id,'product_name',v_name,'unit',v_unit,
      'quantity',v_quantity,'unit_price',v_price,'subtotal',v_price*v_quantity));
  end loop;

  if p_delivery_type='entrega' and v_subtotal<50 then v_delivery_fee:=5; end if;
  v_total:=v_subtotal+v_delivery_fee;

  insert into public.customer_orders(
    request_id,customer_name,customer_phone,delivery_type,address,address_complement,
    neighborhood,city,customer_notes,payment_method,status,payment_status,total,delivery_fee,expires_at
  ) values (
    p_request_id,trim(p_customer_name),trim(p_customer_phone),p_delivery_type,
    nullif(trim(coalesce(p_address,'')),''),nullif(trim(coalesce(p_address_complement,'')),''), 
    nullif(trim(coalesce(p_neighborhood,'')),''),nullif(trim(coalesce(p_city,'')),''), 
    nullif(trim(coalesce(p_customer_notes,'')),''),'online','aguardando_pagamento','pending',
    v_total,v_delivery_fee,now()+interval '20 minutes'
  ) returning id into v_order_id;

  insert into public.customer_order_items(order_id,product_id,product_name,unit,quantity,unit_price,subtotal)
  select v_order_id,(x->>'product_id')::bigint,x->>'product_name',x->>'unit',
    (x->>'quantity')::numeric,(x->>'unit_price')::numeric,(x->>'subtotal')::numeric
  from jsonb_array_elements(v_items) x;

  for v_item in select value from jsonb_array_elements(v_items) order by (value->>'product_id')::bigint loop
    update public.products set estoque_reservado=estoque_reservado+(v_item->>'quantity')::numeric
    where id=(v_item->>'product_id')::bigint;
  end loop;

  return jsonb_build_object('order_id',v_order_id,'subtotal',v_subtotal,
    'delivery_fee',v_delivery_fee,'total',v_total,'items',v_items,
    'payment_status','pending','expires_at',now()+interval '20 minutes');
end;
$$;

-- Confirmação consome o estoque físico e baixa a reserva na mesma transação.
create or replace function public.confirmar_pedido_mp_pago(
  p_order_id bigint,p_mp_order_id text,p_sale_payment text
) returns bigint
language plpgsql security definer set search_path = public
as $$
declare
  v_order public.customer_orders%rowtype;
  v_sale_id bigint;
  v_item record;
  v_stock numeric(12,3);
  v_reserved numeric(12,3);
begin
  if p_sale_payment not in ('pix','dinheiro','cartao') then raise exception 'Forma de pagamento inválida.'; end if;
  select * into v_order from public.customer_orders where id=p_order_id for update;
  if not found then raise exception 'Pedido não encontrado.'; end if;
  if v_order.mp_order_id is distinct from p_mp_order_id then raise exception 'Referência de pagamento divergente.'; end if;
  if v_order.payment_status='approved' and v_order.sale_id is not null then return v_order.sale_id; end if;
  if v_order.payment_status<>'pending' then raise exception 'Pedido não está aguardando pagamento.'; end if;

  for v_item in
    select product_id,sum(quantity) quantity
    from public.customer_order_items where order_id=p_order_id and product_id is not null
    group by product_id order by product_id
  loop
    select estoque,estoque_reservado into v_stock,v_reserved
    from public.products where id=v_item.product_id and ativo=true for update;
    if not found or v_reserved<v_item.quantity or v_stock<v_item.quantity then
      raise exception 'Reserva ou estoque insuficiente para concluir o pedido.';
    end if;
  end loop;

  insert into public.sales(created_by,total,pagamento,status)
  values(null,v_order.total,p_sale_payment,'confirmada') returning id into v_sale_id;

  for v_item in
    select product_id,quantity,unit_price,subtotal
    from public.customer_order_items where order_id=p_order_id and product_id is not null order by product_id
  loop
    insert into public.sale_items(sale_id,product_id,quantidade,preco_unitario,subtotal)
    values(v_sale_id,v_item.product_id,v_item.quantity,v_item.unit_price,v_item.subtotal);
    update public.products set estoque=estoque-v_item.quantity,
      estoque_reservado=greatest(0,estoque_reservado-v_item.quantity)
    where id=v_item.product_id;
  end loop;

  update public.customer_orders set payment_status='approved',paid_at=now(),
    status='recebido',sale_id=v_sale_id where id=p_order_id;
  return v_sale_id;
end;
$$;

-- A venda presencial só pode consumir unidades não reservadas para pedidos online.
create or replace function public.registrar_venda(p_itens jsonb,p_pagamento text)
returns bigint language plpgsql security definer set search_path=public
as $$
declare
  v_item jsonb; v_product_id bigint; v_sale_id bigint;
  v_quantity numeric; v_price numeric; v_stock numeric; v_reserved numeric;
  v_total numeric:=0;
begin
  if auth.uid() is null or not public.is_staff() then raise exception 'Usuário não autenticado ou sem perfil.'; end if;
  if p_pagamento not in ('pix','dinheiro','cartao') then raise exception 'Forma de pagamento inválida.'; end if;
  if p_itens is null or jsonb_typeof(p_itens)<>'array' or jsonb_array_length(p_itens)=0 then raise exception 'A venda precisa ter pelo menos um produto.'; end if;
  -- Agrupar produtos repetidos antes de validar e baixar o estoque.
  for v_item in
    select jsonb_build_object('product_id',x.product_id,'quantity',sum(x.quantity)) as value
    from (
      select coalesce(value->>'product_id',value->>'produto_id',value->>'id')::bigint as product_id,
        coalesce(value->>'quantidade',value->>'quantity')::numeric as quantity
      from jsonb_array_elements(p_itens)
    ) x
    group by x.product_id order by x.product_id
  loop
    v_product_id:=(v_item.value->>'product_id')::bigint;
    v_quantity:=(v_item.value->>'quantity')::numeric;
    if v_product_id is null or v_quantity is null or v_quantity<=0 then raise exception 'Item inválido.'; end if;
    select preco_venda,estoque,estoque_reservado into v_price,v_stock,v_reserved
      from public.products where id=v_product_id and ativo=true for update;
    if not found then raise exception 'Produto % não encontrado ou inativo.',v_product_id; end if;
    if v_stock-coalesce(v_reserved,0)<v_quantity then raise exception 'Estoque disponível insuficiente para o produto %.',v_product_id; end if;
    v_total:=v_total+(v_price*v_quantity);
  end loop;
  insert into public.sales(created_by,total,pagamento,status)
  values(auth.uid(),v_total,p_pagamento,'confirmada') returning id into v_sale_id;
  for v_item in
    select jsonb_build_object('product_id',x.product_id,'quantity',sum(x.quantity)) as value
    from (
      select coalesce(value->>'product_id',value->>'produto_id',value->>'id')::bigint as product_id,
        coalesce(value->>'quantidade',value->>'quantity')::numeric as quantity
      from jsonb_array_elements(p_itens)
    ) x
    group by x.product_id order by x.product_id
  loop
    v_product_id:=(v_item.value->>'product_id')::bigint;
    v_quantity:=(v_item.value->>'quantity')::numeric;
    select preco_venda into v_price from public.products where id=v_product_id;
    insert into public.sale_items(sale_id,product_id,quantidade,preco_unitario,subtotal)
    values(v_sale_id,v_product_id,v_quantity,v_price,v_price*v_quantity);
    update public.products set estoque=estoque-v_quantity where id=v_product_id;
  end loop;
  return v_sale_id;
end;
$$;

revoke all on function public.liberar_reserva_pedido(bigint,text) from public,anon,authenticated;
revoke all on function public.liberar_pedidos_checkout_vencidos() from public,anon,authenticated;
revoke all on function public.criar_pedido_checkout(uuid,text,text,text,text,text,text,text,text,jsonb) from public,anon,authenticated;
revoke all on function public.confirmar_pedido_mp_pago(bigint,text,text) from public,anon,authenticated;
grant execute on function public.liberar_reserva_pedido(bigint,text) to service_role;
grant execute on function public.liberar_pedidos_checkout_vencidos() to service_role;
grant execute on function public.criar_pedido_checkout(uuid,text,text,text,text,text,text,text,text,jsonb) to service_role;
grant execute on function public.confirmar_pedido_mp_pago(bigint,text,text) to service_role;
grant execute on function public.registrar_venda(jsonb,text) to authenticated;

-- O catálogo informa disponibilidade sem revelar quantidades internas.
create or replace function public.listar_produtos_loja()
returns table(product_id bigint,nome text,unidade text,preco numeric(12,2),disponivel boolean)
language plpgsql security definer set search_path=public
as $$
begin
  -- A visita à loja também limpa reservas vencidas, sem expor funções administrativas.
  perform public.liberar_pedidos_checkout_vencidos();
  return query
    select p.id,p.nome,p.unidade,p.preco_venda,(p.estoque-coalesce(p.estoque_reservado,0)>0)
    from public.products p where p.ativo=true order by p.nome;
end;
$$;
revoke all on function public.listar_produtos_loja() from public;
grant execute on function public.listar_produtos_loja() to anon,authenticated;

commit;
