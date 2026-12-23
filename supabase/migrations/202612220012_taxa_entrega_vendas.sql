-- HortiBom — registra a taxa de entrega separadamente na venda
-- Aplicar somente após validar todas as migrações anteriores em ambiente de teste.
begin;

alter table public.sales
  add column if not exists delivery_fee numeric(12,2) not null default 0;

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

  insert into public.sales(created_by,total,delivery_fee,pagamento,status)
  values(null,v_order.total,coalesce(v_order.delivery_fee,0),p_sale_payment,'confirmada') returning id into v_sale_id;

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


commit;
