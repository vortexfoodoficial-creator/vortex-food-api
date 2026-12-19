-- VORTEX FUSION: garante a chave única exigida pelo consumo idempotente de estoque.
-- Não apaga nem corrige duplicidades automaticamente: interrompe para revisão segura.
BEGIN;

DO $check$
DECLARE
  v_has_unique boolean;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='vortex_stock_movements' AND column_name='store_id'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='vortex_stock_movements' AND column_name='idempotency_key'
  ) THEN
    RAISE EXCEPTION 'A tabela vortex_stock_movements precisa ter store_id e idempotency_key antes desta migração.';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.vortex_stock_movements
    WHERE idempotency_key IS NOT NULL
    GROUP BY store_id,idempotency_key
    HAVING COUNT(*)>1
  ) THEN
    RAISE EXCEPTION 'Existem chaves idempotentes duplicadas em vortex_stock_movements. Revise os registros antes de criar o índice único.';
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM pg_index i
    JOIN pg_class t ON t.oid=i.indrelid
    JOIN pg_namespace n ON n.oid=t.relnamespace
    WHERE n.nspname='public'
      AND t.relname='vortex_stock_movements'
      AND i.indisunique
      AND i.indpred IS NULL
      AND pg_get_indexdef(i.indexrelid) LIKE '%(store_id, idempotency_key)%'
  ) INTO v_has_unique;

  IF NOT v_has_unique THEN
    EXECUTE 'CREATE UNIQUE INDEX vortex_stock_movements_store_idempotency_unique
      ON public.vortex_stock_movements (store_id,idempotency_key)';
  END IF;

  IF to_regprocedure('public.rpc_consume_stock_for_order_secure(uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'RPC segura de consumo de estoque não encontrada.';
  END IF;
END;
$check$;

COMMIT;
