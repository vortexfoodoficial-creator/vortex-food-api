-- VORTEX FUSION | Verificação da transação de fechamento de comanda.
-- Executar SOMENTE depois de aplicar a migração 20261166.
-- Somente leitura.

DO $check$
DECLARE v_source text;
BEGIN
  IF to_regprocedure('public.rpc_close_table_atomic(uuid,integer,jsonb,text[],text,numeric,numeric)') IS NULL THEN
    RAISE EXCEPTION 'FALHA: RPC atômica de fechamento de comanda ausente.';
  END IF;

  SELECT pg_get_functiondef(to_regprocedure('public.rpc_close_table_atomic(uuid,integer,jsonb,text[],text,numeric,numeric)'))
    INTO v_source;

  IF position('rpc_create_sale' IN v_source)=0
     OR position('vortex_kds_orders' IN v_source)=0
     OR position('vortex_table_carts' IN v_source)=0 THEN
    RAISE EXCEPTION 'FALHA: fechamento não cobre venda, KDS e carrinho na mesma transação.';
  END IF;

  IF position('paymethod' IN v_source)=0 OR position('pay_method' IN v_source)=0
     OR position('cashgiven' IN v_source)=0 OR position('change' IN v_source)=0 THEN
    RAISE EXCEPTION 'FALHA: dados de pagamento não são sincronizados no KDS.';
  END IF;

  IF position('pendingSale' IN v_source)=0 THEN
    RAISE EXCEPTION 'FALHA: RPC não valida o snapshot pendente antes de liberar a mesa.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc
    WHERE oid=to_regprocedure('public.rpc_close_table_atomic(uuid,integer,jsonb,text[],text,numeric,numeric)')
      AND prosecdef
  ) THEN
    RAISE EXCEPTION 'FALHA: RPC precisa ser SECURITY DEFINER.';
  END IF;

  IF has_function_privilege('anon','public.rpc_close_table_atomic(uuid,integer,jsonb,text[],text,numeric,numeric)','EXECUTE')
     OR NOT has_function_privilege('authenticated','public.rpc_close_table_atomic(uuid,integer,jsonb,text[],text,numeric,numeric)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: permissões da RPC de fechamento estão incorretas.';
  END IF;
END;
$check$;
