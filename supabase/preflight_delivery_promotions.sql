-- VORTEX FOOD | Pré-verificação somente leitura: cupons, promoções e cotação de entrega.
-- Execute ANTES de qualquer migração 20261145–20261159 no SQL Editor do Supabase.
-- Este arquivo contém somente SELECT; não cria, altera ou apaga objetos/dados.
-- Se algum item "exists" for false, interrompa a implantação e investigue a dependência.

-- 1) Tabelas-base esperadas ANTES das oito migrações deste pacote.
WITH required(table_name) AS (
  VALUES
    ('vortex_stores'),
    ('vortex_store_documents'),
    ('vortex_kds_orders'),
    ('vortex_sales_history'),
    ('vortex_order_item_events'),
    ('vortex_stock_movements'),
    ('vortex_store_members'),
    ('vortex_table_carts')
)
SELECT
  required.table_name,
  to_regclass(format('%I.%I', 'public', required.table_name)) IS NOT NULL AS exists,
  to_regclass(format('%I.%I', 'public', required.table_name)) AS resolved_object
FROM required
ORDER BY required.table_name;

-- 2) Funções-base chamadas pelo pacote antes/depois das novas funções serem criadas.
-- A consulta verifica nomes e schemas sem assumir uma assinatura específica.
WITH required(function_name) AS (
  VALUES
    ('vortex_user_has_store_access'),
    ('vortex_user_has_permission'),
    ('vortex_public_rate_limit_allow'),
    ('rpc_get_public_delivery_enabled'),
    ('rpc_get_public_delivery_menu'),
    ('rpc_create_public_delivery_order')
),
found AS (
  SELECT p.proname, n.nspname,
         string_agg(pg_get_function_identity_arguments(p.oid), '; ' ORDER BY p.oid) AS signatures
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
  GROUP BY p.proname, n.nspname
)
SELECT required.function_name,
       COALESCE(found.nspname = 'public', false) AS exists_in_public,
       found.signatures
FROM required
LEFT JOIN found ON found.proname = required.function_name
ORDER BY required.function_name;

-- 3) Extensão usada para SHA-256/digest nas cotações e identificadores.
SELECT
  e.extname,
  n.nspname AS installed_schema,
  e.extversion
FROM pg_extension e
JOIN pg_namespace n ON n.oid = e.extnamespace
WHERE e.extname = 'pgcrypto';

-- 4) Confirma se o histórico padrão de migrações do Supabase está disponível.
-- Se existir, consulte as versões aplicadas na seção 5.
SELECT
  to_regclass('supabase_migrations.schema_migrations') IS NOT NULL
    AS supabase_migration_history_exists;

-- 5) Execute SOMENTE se a consulta 4 retornar true.
-- Mostra as migrações de pré-requisito 20261105–20261144 já registradas.
-- SELECT version
-- FROM supabase_migrations.schema_migrations
-- WHERE version BETWEEN '20261105' AND '20261144'
-- ORDER BY version;

-- 6) Inventário das colunas-chave das tabelas-base.
-- A ausência de uma coluna relevante deve ser investigada antes de aplicar o pacote.
SELECT table_name, column_name, data_type, is_nullable
FROM information_schema.columns
WHERE table_schema = 'public'
  AND table_name IN (
    'vortex_stores',
    'vortex_store_documents',
    'vortex_kds_orders',
    'vortex_sales_history',
    'vortex_order_item_events',
    'vortex_stock_movements',
    'vortex_store_members',
    'vortex_table_carts'
  )
ORDER BY table_name, ordinal_position;


-- 8) Auditoria complementar de sincronização KDS/Estoque.
-- Confirma a RPC de consumo seguro e a chave única exigida pelo ON CONFLICT.
SELECT
  indexname,
  indexdef
FROM pg_indexes
WHERE schemaname='public' AND tablename='vortex_stock_movements'
ORDER BY indexname;

SELECT
  store_id,
  idempotency_key,
  COUNT(*) AS duplicate_count
FROM public.vortex_stock_movements
WHERE idempotency_key IS NOT NULL
GROUP BY store_id,idempotency_key
HAVING COUNT(*)>1
ORDER BY duplicate_count DESC;

SELECT
  p.oid::regprocedure AS function_signature,
  p.prosecdef AS security_definer,
  p.proconfig AS function_settings,
  has_function_privilege('anon',p.oid,'EXECUTE') AS anon_can_execute,
  has_function_privilege('authenticated',p.oid,'EXECUTE') AS authenticated_can_execute
FROM pg_proc p
JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public'
  AND p.proname IN (
    'rpc_consume_stock_for_order_secure',
    'rpc_consume_stock_for_order',
    'rpc_adjust_stock_item',
    'rpc_save_stock_items',
    'rpc_get_kds_orders',
    'rpc_create_pdv_order_atomic',
    'rpc_close_table_atomic',
    'rpc_cancel_kds_item',
    'rpc_update_kds_order_status',
    'rpc_get_table_carts',
    'rpc_save_table_cart',
    'rpc_get_store_document',
    'rpc_save_store_document'
  )
ORDER BY p.proname,p.oid::regprocedure::text;

-- Definição da RPC de leitura do KDS: necessária para confirmar se o retorno
-- inclui pedidos em todos os estados ou somente o recorte operacional.
SELECT p.oid::regprocedure AS function_signature, pg_get_functiondef(p.oid) AS definition
FROM pg_proc p
JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public' AND p.proname='rpc_get_kds_orders';

-- Definição da RPC de cadastro de estoque: confirma que alteração de saldo
-- está restrita ao fluxo de movimento auditável.
SELECT p.oid::regprocedure AS function_signature, pg_get_functiondef(p.oid) AS definition
FROM pg_proc p
JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public' AND p.proname='rpc_save_stock_items';

-- Assinaturas antigas de carrinho sem store_id: devem ficar sem EXECUTE
-- para authenticated após a migração 20261168.
SELECT
  p.oid::regprocedure AS function_signature,
  has_function_privilege('authenticated',p.oid,'EXECUTE') AS authenticated_can_execute
FROM pg_proc p
JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public'
  AND p.proname IN ('rpc_get_table_carts','rpc_save_table_cart')
ORDER BY p.proname,p.oid::regprocedure::text;

-- Definições de operações KDS críticas para revisar isolamento e sincronização.
SELECT p.oid::regprocedure AS function_signature, pg_get_functiondef(p.oid) AS definition
FROM pg_proc p
JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public'
  AND p.proname IN ('rpc_get_kds_orders','rpc_cancel_kds_item','rpc_update_kds_order_status')
ORDER BY p.proname,p.oid::regprocedure::text;

-- Confirma que as RPCs genéricas de documentos aceitam chaves por loja
-- (incluindo financial_bank_accounts) e validam acesso/permissão no servidor.
SELECT p.oid::regprocedure AS function_signature, pg_get_functiondef(p.oid) AS definition
FROM pg_proc p
JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public'
  AND p.proname IN ('rpc_get_store_document','rpc_save_store_document')
ORDER BY p.proname,p.oid::regprocedure::text;

SELECT column_name, data_type, is_nullable
FROM information_schema.columns
WHERE table_schema='public' AND table_name='vortex_store_documents'
ORDER BY ordinal_position;
