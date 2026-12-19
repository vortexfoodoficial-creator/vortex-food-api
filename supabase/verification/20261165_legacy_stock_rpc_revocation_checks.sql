-- VORTEX FUSION | Verificação pós-implantação da revogação da RPC legada de estoque.
-- Executar SOMENTE depois de aplicar a migração 20261165.
-- Somente leitura.

DO $check$
BEGIN
  IF to_regprocedure('public.rpc_consume_stock_for_order(uuid,text,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'FALHA: a assinatura legada não foi encontrada para validar a revogação.';
  END IF;

  IF has_function_privilege('authenticated','public.rpc_consume_stock_for_order(uuid,text,jsonb)','EXECUTE')
     OR has_function_privilege('anon','public.rpc_consume_stock_for_order(uuid,text,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: a RPC legada ainda pode ser executada por anon/authenticated.';
  END IF;

  IF NOT has_function_privilege('authenticated','public.rpc_consume_stock_for_order_secure(uuid,text)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: a RPC segura de consumo não está disponível ao perfil authenticated.';
  END IF;
END;
$check$;

SELECT
  has_function_privilege('anon','public.rpc_consume_stock_for_order(uuid,text,jsonb)','EXECUTE') AS anon_can_use_legacy_rpc,
  has_function_privilege('authenticated','public.rpc_consume_stock_for_order(uuid,text,jsonb)','EXECUTE') AS authenticated_can_use_legacy_rpc,
  has_function_privilege('authenticated','public.rpc_consume_stock_for_order_secure(uuid,text)','EXECUTE') AS authenticated_can_use_secure_rpc;
