-- HortiBom — catálogo público seguro da loja virtual
-- Expõe somente campos comerciais de produtos ativos. Não libera leitura direta da tabela interna.

begin;

create or replace function public.listar_produtos_loja()
returns table (
  product_id bigint,
  nome text,
  unidade text,
  preco numeric(12,2),
  disponivel boolean
)
language sql
stable
security definer
set search_path = public
as $$
  select p.id, p.nome, p.unidade, p.preco_venda, (p.estoque > 0) as disponivel
  from public.products p
  where p.ativo = true
  order by p.nome;
$$;

revoke all on function public.listar_produtos_loja() from public;
grant execute on function public.listar_produtos_loja() to anon, authenticated;

commit;
