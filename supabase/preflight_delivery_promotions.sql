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
