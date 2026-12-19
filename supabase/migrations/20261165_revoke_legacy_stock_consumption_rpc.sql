-- VORTEX FUSION: revoga a RPC antiga que permitia baixa sem permissão stock.consume/KDS.
-- A aplicação usa rpc_consume_stock_for_order_secure(uuid,text); esta assinatura
-- legada aceitava qualquer membro autenticado da loja e não verificava permissão de estoque.
BEGIN;

REVOKE ALL ON FUNCTION public.rpc_consume_stock_for_order(uuid,text,jsonb)
  FROM PUBLIC,anon,authenticated;

COMMIT;
