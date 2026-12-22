alter table public.cash_sessions
  add column if not exists valor_esperado numeric(12,2),
  add column if not exists diferenca numeric(12,2);

comment on column public.cash_sessions.valor_esperado is
  'Valor em dinheiro esperado no caixa no momento do fechamento.';
comment on column public.cash_sessions.diferenca is
  'Diferença entre dinheiro contado e valor esperado; positivo = sobra, negativo = falta.';
