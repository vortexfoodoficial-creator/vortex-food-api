-- VORTEX FUSION | Verificação do consumo de estoque no fechamento da mesa.
-- Executar SOMENTE depois de aplicar a migração 20261167.
-- Somente leitura.

DO $check$
DECLARE v_stock text; v_close text;
BEGIN
  SELECT pg_get_functiondef(to_regprocedure('public.rpc_consume_stock_for_order_secure(uuid,text)'))
    INTO v_stock;
  SELECT pg_get_functiondef(to_regprocedure('public.rpc_close_table_atomic(uuid,integer,jsonb,text[],text,numeric,numeric)'))
    INTO v_close;

  IF v_stock IS NULL OR v_close IS NULL THEN
    RAISE EXCEPTION 'FALHA: RPC segura de estoque ou fechamento de comanda ausente.';
  END IF;

  IF position('v_order.status=''finished''' IN v_stock)=0
     OR position('tables.close' IN v_stock)=0 THEN
    RAISE EXCEPTION 'FALHA: RPC segura não permite consumo idempotente de comanda finalizada com permissão tables.close.';
  END IF;

  IF position('rpc_consume_stock_for_order_secure' IN v_close)=0 THEN
    RAISE EXCEPTION 'FALHA: fechamento atômico não registra consumo de estoque.';
  END IF;

  IF position('stock_movements' IN v_close)=0 THEN
    RAISE EXCEPTION 'FALHA: resultado do fechamento não informa movimentos de estoque.';
  END IF;
END;
$check$;
