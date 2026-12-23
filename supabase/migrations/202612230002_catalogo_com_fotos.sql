-- Atualiza o catálogo público para entregar a URL da foto de cada produto.
begin;
drop function if exists public.listar_produtos_loja();
create function public.listar_produtos_loja()
returns table(product_id bigint,nome text,unidade text,preco numeric(12,2),disponivel boolean,image_url text)
language plpgsql security definer set search_path=public
as $$
begin
  perform public.liberar_pedidos_checkout_vencidos();
  return query
    select p.id,p.nome,p.unidade,p.preco_venda,
      (p.estoque-coalesce(p.estoque_reservado,0)>0),p.image_url
    from public.products p where p.ativo=true order by p.nome;
end;
$$;
revoke all on function public.listar_produtos_loja() from public;
grant execute on function public.listar_produtos_loja() to anon,authenticated;
commit;
