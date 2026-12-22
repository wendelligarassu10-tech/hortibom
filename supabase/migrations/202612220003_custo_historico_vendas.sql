-- HortiBom: custo histórico dos itens vendidos
-- Registra o custo médio do produto no instante da venda.
-- Itens antigos permanecem com custo_unitario_historico NULL.

alter table public.sale_items
  add column if not exists custo_unitario_historico numeric(12,4);

create or replace function public.registrar_custo_historico_venda()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.custo_unitario_historico is null then
    select p.custo_unitario
      into new.custo_unitario_historico
    from public.products p
    where p.id = new.product_id;
  end if;

  return new;
end;
$$;

drop trigger if exists trg_sale_items_custo_historico
  on public.sale_items;

create trigger trg_sale_items_custo_historico
before insert on public.sale_items
for each row
execute function public.registrar_custo_historico_venda();
