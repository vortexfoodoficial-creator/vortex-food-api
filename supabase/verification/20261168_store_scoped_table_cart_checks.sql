-- VORTEX FUSION | Verificação pós-implantação das RPCs de comanda por loja.
-- Executar SOMENTE depois de aplicar a migração 20261168.
-- Somente leitura.

DO $check$
DECLARE v_get text; v_save text;
BEGIN
  IF to_regprocedure('public.rpc_get_table_carts(uuid)') IS NULL
     OR to_regprocedure('public.rpc_save_table_cart(uuid,integer,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'FALHA: RPCs de comanda com store_id explícito ausentes.';
  END IF;

  IF has_function_privilege('anon','public.rpc_get_table_carts(uuid)','EXECUTE')
     OR has_function_privilege('anon','public.rpc_save_table_cart(uuid,integer,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil anon não pode consultar ou alterar comandas.';
  END IF;

  IF has_function_privilege('authenticated','public.rpc_get_table_carts()','EXECUTE')
     OR has_function_privilege('authenticated','public.rpc_save_table_cart(integer,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: RPCs antigas sem store_id continuam disponíveis.';
  END IF;

  IF NOT has_function_privilege('authenticated','public.rpc_get_table_carts(uuid)','EXECUTE')
     OR NOT has_function_privilege('authenticated','public.rpc_save_table_cart(uuid,integer,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil authenticated não recebeu as novas RPCs.';
  END IF;

  SELECT pg_get_functiondef(to_regprocedure('public.rpc_get_table_carts(uuid)')) INTO v_get;
  SELECT pg_get_functiondef(to_regprocedure('public.rpc_save_table_cart(uuid,integer,jsonb)')) INTO v_save;

  IF position('vortex_user_has_store_access(p_store_id)' IN v_get)=0
     OR position('vortex_user_has_store_access(p_store_id)' IN v_save)=0 THEN
    RAISE EXCEPTION 'FALHA: as novas RPCs não validam acesso à loja explícita.';
  END IF;

  IF to_regprocedure('public.rpc_close_table_atomic(uuid,integer,jsonb,text[],text,numeric,numeric)') IS NULL THEN
    RAISE EXCEPTION 'FALHA: RPC transacional de fechamento de comanda ausente.';
  END IF;
END;
$check$;

SELECT
  has_function_privilege('authenticated','public.rpc_get_table_carts(uuid)','EXECUTE') AS auth_can_get_store_carts,
  has_function_privilege('authenticated','public.rpc_save_table_cart(uuid,integer,jsonb)','EXECUTE') AS auth_can_save_store_cart,
  has_function_privilege('authenticated','public.rpc_get_table_carts()','EXECUTE') AS auth_can_use_legacy_get,
  has_function_privilege('authenticated','public.rpc_save_table_cart(integer,jsonb)','EXECUTE') AS auth_can_use_legacy_save;
