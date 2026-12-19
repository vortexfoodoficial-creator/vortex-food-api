-- VORTEX FUSION | Verificação pós-implantação da idempotência de estoque.
-- Executar SOMENTE depois de aplicar a migração 20261163.
-- Somente leitura.

DO $check$
DECLARE v_source text;
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_index i
    JOIN pg_class t ON t.oid=i.indrelid
    JOIN pg_namespace n ON n.oid=t.relnamespace
    WHERE n.nspname='public'
      AND t.relname='vortex_stock_movements'
      AND i.indisunique
      AND i.indpred IS NULL
      AND pg_get_indexdef(i.indexrelid) LIKE '%(store_id, idempotency_key)%'
  ) THEN
    RAISE EXCEPTION 'FALHA: falta índice único (store_id,idempotency_key) em vortex_stock_movements.';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.vortex_stock_movements
    WHERE idempotency_key IS NOT NULL
    GROUP BY store_id,idempotency_key
    HAVING COUNT(*)>1
  ) THEN
    RAISE EXCEPTION 'FALHA: ainda existem chaves idempotentes duplicadas.';
  END IF;

  IF to_regprocedure('public.rpc_consume_stock_for_order_secure(uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'FALHA: RPC segura de consumo de estoque ausente.';
  END IF;

  SELECT pg_get_functiondef(to_regprocedure('public.rpc_consume_stock_for_order_secure(uuid,text)'))
    INTO v_source;
  IF position('ON CONFLICT (store_id,idempotency_key)' IN v_source)=0 THEN
    RAISE EXCEPTION 'FALHA: RPC segura não usa a chave idempotente esperada.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc
    WHERE oid=to_regprocedure('public.rpc_consume_stock_for_order_secure(uuid,text)')
      AND prosecdef
  ) THEN
    RAISE EXCEPTION 'FALHA: RPC segura de consumo precisa ser SECURITY DEFINER.';
  END IF;

  IF has_function_privilege('anon','public.rpc_consume_stock_for_order_secure(uuid,text)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil anon não pode consumir estoque.';
  END IF;

  IF NOT has_function_privilege('authenticated','public.rpc_consume_stock_for_order_secure(uuid,text)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil authenticated não recebeu permissão para a RPC segura.';
  END IF;
END;
$check$;

SELECT
  has_function_privilege('anon','public.rpc_consume_stock_for_order_secure(uuid,text)','EXECUTE') AS anon_can_consume_stock,
  has_function_privilege('authenticated','public.rpc_consume_stock_for_order_secure(uuid,text)','EXECUTE') AS authenticated_can_consume_stock,
  to_regprocedure('public.rpc_consume_stock_for_order_secure(uuid,text)') IS NOT NULL AS secure_stock_rpc_exists;
