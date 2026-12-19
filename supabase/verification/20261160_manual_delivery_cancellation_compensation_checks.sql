-- VORTEX FUSION | Verificação pós-implantação da compensação manual por cancelamento.
-- Executar SOMENTE depois de aplicar a migração 20261160 no ambiente de teste/produção.
-- Somente leitura: falha com mensagem clara se uma dependência não estiver pronta.

DO $check$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='vortex_delivery_courier_ledger'
      AND column_name='entry_type' AND data_type='text'
  ) THEN
    RAISE EXCEPTION 'FALHA: vortex_delivery_courier_ledger.entry_type ausente.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='vortex_delivery_courier_ledger'
      AND column_name='entry_at' AND data_type='timestamp with time zone' AND is_nullable='NO'
  ) THEN
    RAISE EXCEPTION 'FALHA: vortex_delivery_courier_ledger.entry_at ausente.';
  END IF;

  IF position('already_registered' IN pg_get_functiondef(to_regprocedure('public.rpc_register_delivery_courier_compensation(uuid,uuid,text,numeric,text)')))=0 THEN
    RAISE EXCEPTION 'FALHA: reenvios da decisão de compensação não são idempotentes.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='vortex_delivery_courier_ledger'
      AND column_name='decision_notes'
  ) THEN
    RAISE EXCEPTION 'FALHA: coluna de observação da decisão ausente no ledger.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='vortex_delivery_courier_ledger'
      AND column_name='delivered_at' AND is_nullable='YES'
  ) THEN
    RAISE EXCEPTION 'FALHA: delivered_at precisa aceitar NULL para compensações que não são entregas.';
  END IF;

  IF to_regprocedure('public.rpc_register_delivery_courier_compensation(uuid,uuid,text,numeric,text)') IS NULL THEN
    RAISE EXCEPTION 'FALHA: RPC de compensação manual ausente.';
  END IF;

  IF to_regprocedure('public.rpc_get_delivery_courier_earnings(uuid,date,date,uuid)') IS NULL THEN
    RAISE EXCEPTION 'FALHA: RPC de extrato do entregador ausente.';
  END IF;

  IF has_function_privilege('anon','public.rpc_register_delivery_courier_compensation(uuid,uuid,text,numeric,text)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil anon não pode executar a RPC de compensação.';
  END IF;

  IF NOT has_function_privilege('authenticated','public.rpc_register_delivery_courier_compensation(uuid,uuid,text,numeric,text)','EXECUTE') THEN
    RAISE EXCEPTION 'FALHA: perfil authenticated não recebeu acesso à RPC protegida.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='vortex_sales_history'
      AND column_name='public_request_id' AND data_type='uuid'
  ) THEN
    RAISE EXCEPTION 'FALHA: sales_history.public_request_id ausente; checkout público não pode sincronizar idempotência.';
  END IF;

  IF to_regclass('public.vortex_sales_history_public_request_unique') IS NULL THEN
    RAISE EXCEPTION 'FALHA: índice único de public_request_id no histórico de vendas ausente.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_class
    WHERE oid='public.vortex_delivery_courier_ledger'::regclass
      AND relrowsecurity
  ) THEN
    RAISE EXCEPTION 'FALHA: RLS não está habilitado no ledger dos entregadores.';
  END IF;

  IF has_table_privilege('authenticated','public.vortex_delivery_courier_ledger','SELECT')
     OR has_table_privilege('authenticated','public.vortex_delivery_courier_ledger','INSERT')
     OR has_table_privilege('authenticated','public.vortex_delivery_courier_ledger','UPDATE') THEN
    RAISE EXCEPTION 'FALHA: o navegador não pode acessar diretamente o ledger dos entregadores.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc
    WHERE oid=to_regprocedure('public.rpc_register_delivery_courier_compensation(uuid,uuid,text,numeric,text)')
      AND prosecdef
  ) THEN
    RAISE EXCEPTION 'FALHA: a RPC de compensação precisa ser SECURITY DEFINER.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgname='vortex_delivery_courier_ledger_entry_at_sync'
      AND tgrelid='public.vortex_delivery_courier_ledger'::regclass
      AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION 'FALHA: preenchimento da data original dos lançamentos recuperados ausente.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgname='vortex_discount_redemptions_reversal_sync'
      AND tgrelid='public.vortex_sales_history'::regclass
      AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION 'FALHA: sincronização de estorno de cupons/promoções com o histórico de vendas ausente.';
  END IF;
END;
$check$;

-- Resumo de estrutura, grants e tipos de lançamento disponíveis.
SELECT
  column_name,
  data_type,
  is_nullable,
  column_default
FROM information_schema.columns
WHERE table_schema='public'
  AND table_name='vortex_delivery_courier_ledger'
  AND column_name IN ('entry_type','entry_at','decision_notes','delivered_at','amount','payout_status')
ORDER BY ordinal_position;

SELECT
  has_function_privilege('anon','public.rpc_register_delivery_courier_compensation(uuid,uuid,text,numeric,text)','EXECUTE') AS anon_can_register_compensation,
  has_function_privilege('authenticated','public.rpc_register_delivery_courier_compensation(uuid,uuid,text,numeric,text)','EXECUTE') AS authenticated_can_call_guarded_rpc,
  to_regclass('public.vortex_sales_history_public_request_unique') IS NOT NULL AS public_request_id_unique_index_exists;
