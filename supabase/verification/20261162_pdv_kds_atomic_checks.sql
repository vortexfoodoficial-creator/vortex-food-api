-- VORTEX FUSION | Verificação pós-implantação da gravação transacional PDV + KDS.
-- Executar SOMENTE depois de aplicar a migração 20261162.
-- Somente leitura.

DO $check$
DECLARE v_source text;
BEGIN
  IF to_regprocedure('public.rpc_create_pdv_order_atomic(uuid,jsonb,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'FALHA: RPC transacional do PDV não encontrada.';
  END IF;

  SELECT pg_get_functiondef(to_regprocedure('public.rpc_create_pdv_order_atomic(uuid,jsonb,jsonb)'))
    INTO v_source;

  IF position('rpc_create_sale' IN v_source)=0 OR position('rpc_create_kds_order' IN v_source)=0 THEN
    RAISE EXCEPTION 'FALHA: a RPC transacional precisa chamar criação de venda e KDS na mesma transação.';
  END IF;

  IF position('itemId' IN v_source)=0 OR position('item_id' IN v_source)=0 THEN
    RAISE EXCEPTION 'FALHA: validação de identidade dos itens entre venda e KDS ausente.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc
    WHERE oid=to_regprocedure('public.rpc_create_pdv_order_atomic(uuid,jsonb,jsonb)')
      AND prosecdef
  ) THEN
    RAISE EXCEPTION 'FALHA: RPC transacional precisa ser SECURITY DEFINER com validações internas.';
  END IF;

  IF has_function_privilege('anon','public.rpc_create_pdv_order_atomic(uuid,jsonb,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil anon não pode criar venda PDV.';
  END IF;

  IF NOT has_function_privilege('authenticated','public.rpc_create_pdv_order_atomic(uuid,jsonb,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil authenticated não recebeu acesso à RPC transacional.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='vortex_kds_orders' AND column_name='paymethod'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='vortex_kds_orders' AND column_name='pay_method'
  ) THEN
    RAISE EXCEPTION 'FALHA: aliases de pagamento do KDS não estão disponíveis.';
  END IF;

  SELECT pg_get_functiondef(to_regprocedure('public.rpc_create_kds_order(uuid,jsonb)'))
    INTO v_source;
  IF position('paymethod' IN v_source)=0 OR position('pay_method' IN v_source)=0 THEN
    RAISE EXCEPTION 'FALHA: RPC de criação do KDS não sincroniza aliases de pagamento.';
  END IF;
END;
$check$;

SELECT
  has_function_privilege('anon','public.rpc_create_pdv_order_atomic(uuid,jsonb,jsonb)','EXECUTE') AS anon_can_create_pdv_order,
  has_function_privilege('authenticated','public.rpc_create_pdv_order_atomic(uuid,jsonb,jsonb)','EXECUTE') AS authenticated_can_create_pdv_order,
  to_regprocedure('public.rpc_create_pdv_order_atomic(uuid,jsonb,jsonb)') IS NOT NULL AS atomic_rpc_exists;
