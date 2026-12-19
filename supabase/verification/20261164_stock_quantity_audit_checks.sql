-- VORTEX FUSION | Verificação pós-implantação da integridade do saldo de estoque.
-- Executar SOMENTE depois de aplicar a migração 20261164.
-- Somente leitura.

DO $check$
DECLARE v_source text;
BEGIN
  IF to_regprocedure('public.rpc_save_stock_items(uuid,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'FALHA: RPC de cadastro/edição de itens de estoque ausente.';
  END IF;

  SELECT pg_get_functiondef(to_regprocedure('public.rpc_save_stock_items(uuid,jsonb)'))
    INTO v_source;

  IF position('v_qty IS DISTINCT FROM v_existing.qty' IN v_source)=0
     OR position('Entrada ou saída' IN v_source)=0 THEN
    RAISE EXCEPTION 'FALHA: edição cadastral ainda pode alterar saldo sem movimento.';
  END IF;

  IF position('stock_initial_' IN v_source)=0
     OR position('INSERT INTO public.vortex_stock_movements' IN v_source)=0 THEN
    RAISE EXCEPTION 'FALHA: cadastro com saldo inicial não gera movimento auditável.';
  END IF;

  IF position('qty=CASE WHEN v_adjust' IN v_source)>0 THEN
    RAISE EXCEPTION 'FALHA: RPC ainda atualiza saldo diretamente na edição.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc
    WHERE oid=to_regprocedure('public.rpc_save_stock_items(uuid,jsonb)')
      AND prosecdef
  ) THEN
    RAISE EXCEPTION 'FALHA: rpc_save_stock_items precisa ser SECURITY DEFINER.';
  END IF;

  IF has_function_privilege('anon','public.rpc_save_stock_items(uuid,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil anon não pode alterar itens de estoque.';
  END IF;

  IF NOT has_function_privilege('authenticated','public.rpc_save_stock_items(uuid,jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil authenticated não recebeu acesso à RPC de estoque.';
  END IF;

  IF to_regprocedure('public.rpc_adjust_stock_item(uuid,text,text,numeric,numeric,text,text)') IS NULL THEN
    RAISE EXCEPTION 'FALHA: RPC de entrada/saída auditável não encontrada.';
  END IF;
END;
$check$;

SELECT
  has_function_privilege('anon','public.rpc_save_stock_items(uuid,jsonb)','EXECUTE') AS anon_can_edit_stock,
  has_function_privilege('authenticated','public.rpc_save_stock_items(uuid,jsonb)','EXECUTE') AS authenticated_can_edit_stock,
  to_regprocedure('public.rpc_adjust_stock_item(uuid,text,text,numeric,numeric,text,text)') IS NOT NULL AS stock_adjust_rpc_exists;
