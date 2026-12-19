-- VORTEX FUSION | Verificação pós-implantação da segurança do cancelamento integral.
-- Executar SOMENTE depois de aplicar a migração 20261161.
-- Somente leitura.

DO $check$
DECLARE v_source text;
BEGIN
  SELECT pg_get_functiondef(to_regprocedure('public.rpc_cancel_order(uuid,text,text)'))
  INTO v_source;

  IF v_source IS NULL THEN
    RAISE EXCEPTION 'FALHA: rpc_cancel_order(uuid,text,text) não encontrada.';
  END IF;

  IF position('vortex_user_has_permission' IN v_source)=0 THEN
    RAISE EXCEPTION 'FALHA: rpc_cancel_order não valida permissões no servidor.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc
    WHERE oid=to_regprocedure('public.rpc_cancel_order(uuid,text,text)')
      AND prosecdef
  ) THEN
    RAISE EXCEPTION 'FALHA: rpc_cancel_order precisa executar como SECURITY DEFINER com permissões validadas internamente.';
  END IF;

  IF position('order_cancelled_before_dispatch' IN v_source)=0 THEN
    RAISE EXCEPTION 'FALHA: cancelamento antes da saída não sincroniza a parada da rota.';
  END IF;

  IF has_function_privilege('anon','public.rpc_cancel_order(uuid,text,text)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil anon não pode cancelar pedidos.';
  END IF;

  IF has_function_privilege('authenticated','public.rpc_cancel_order(text,text)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: assinatura antiga sem store_id ainda está liberada.';
  END IF;

  IF NOT has_function_privilege('authenticated','public.rpc_cancel_order(uuid,text,text)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil authenticated não recebeu execução da RPC protegida.';
  END IF;
END;
$check$;

SELECT
  p.oid::regprocedure AS function_signature,
  p.prosecdef AS security_definer,
  has_function_privilege('anon',p.oid,'EXECUTE') AS anon_can_execute,
  has_function_privilege('authenticated',p.oid,'EXECUTE') AS authenticated_can_execute
FROM pg_proc p
WHERE p.oid=to_regprocedure('public.rpc_cancel_order(uuid,text,text)');
