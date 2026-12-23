-- HortiBom — recebimento seguro de pedidos da loja virtual
-- Pagamento presencial na retirada. Não baixa estoque nem registra venda.
begin;

alter table public.customer_orders
  add column if not exists request_id uuid;

create unique index if not exists customer_orders_request_id_uidx
  on public.customer_orders(request_id)
  where request_id is not null;

create or replace function public.criar_pedido_cliente(
  p_request_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_payment_method text,
  p_items jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order_id bigint;
  v_total numeric(12,2) := 0;
  v_item record;
  v_price numeric(12,2);
  v_stock numeric(12,3);
begin
  if p_request_id is null then raise exception 'Identificador do pedido inválido.'; end if;
  if length(trim(coalesce(p_customer_name,''))) not between 2 and 120 then
    raise exception 'Informe o nome do cliente.';
  end if;
  if length(trim(coalesce(p_customer_phone,''))) not between 8 and 30 then
    raise exception 'Informe um telefone válido.';
  end if;
  if p_payment_method not in ('pix','dinheiro','cartao') then
    raise exception 'Forma de pagamento inválida.';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) = 0 or jsonb_array_length(p_items) > 50 then
    raise exception 'O pedido deve ter entre 1 e 50 itens.';
  end if;

  select id into v_order_id from public.customer_orders where request_id = p_request_id;
  if v_order_id is not null then
    return jsonb_build_object('id',v_order_id,'duplicate',true);
  end if;

  for v_item in
    select (x->>'product_id')::bigint as product_id,
           sum((x->>'quantity')::numeric)::numeric(12,3) as quantity
    from jsonb_array_elements(p_items) x
    group by (x->>'product_id')::bigint
  loop
    if v_item.product_id is null or v_item.quantity is null
       or v_item.quantity <= 0 or v_item.quantity > 1000 then
      raise exception 'Produto ou quantidade inválida.';
    end if;
    select preco_venda, estoque into v_price, v_stock
      from public.products
      where id = v_item.product_id and ativo = true
      for share;
    if not found then raise exception 'Produto não encontrado ou indisponível.'; end if;
    if v_stock < v_item.quantity then
      raise exception 'Estoque insuficiente para um ou mais produtos.';
    end if;
    v_total := v_total + (v_price * v_item.quantity);
  end loop;

  insert into public.customer_orders(
    request_id, customer_name, customer_phone, delivery_type,
    payment_method, status, total
  ) values (
    p_request_id, trim(p_customer_name), trim(p_customer_phone),
    'retirada', p_payment_method, 'recebido', v_total
  ) returning id into v_order_id;

  for v_item in
    select (x->>'product_id')::bigint as product_id,
           sum((x->>'quantity')::numeric)::numeric(12,3) as quantity
    from jsonb_array_elements(p_items) x
    group by (x->>'product_id')::bigint
  loop
    select preco_venda, nome, unidade into v_price, v_item.product_name, v_item.unit
      from public.products where id = v_item.product_id;
    insert into public.customer_order_items(
      order_id, product_id, product_name, unit, quantity, unit_price, subtotal
    ) values (
      v_order_id, v_item.product_id, v_item.product_name, v_item.unit,
      v_item.quantity, v_price, round(v_price * v_item.quantity, 2)
    );
  end loop;

  return jsonb_build_object('id',v_order_id,'total',v_total,'duplicate',false);
end;
$$;

revoke all on function public.criar_pedido_cliente(uuid,text,text,text,jsonb) from public, anon, authenticated;
grant execute on function public.criar_pedido_cliente(uuid,text,text,text,jsonb) to service_role;

commit;
