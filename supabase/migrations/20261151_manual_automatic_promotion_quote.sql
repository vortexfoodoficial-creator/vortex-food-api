-- VORTEX FUSION
-- Prévia segura de promoções automáticas no pedido manual para exibir o total
-- correto antes de confirmar pagamento em dinheiro. O checkout recalcula tudo.
-- NÃO executar até receber a confirmação de que o pacote de migrações está pronto.

BEGIN;

CREATE OR REPLACE FUNCTION public.rpc_quote_manual_automatic_promotion(
  p_store_id uuid,
  p_customer_phone text,
  p_items jsonb,
  p_delivery_fee numeric,
  p_existing_delivery_discount numeric DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions
AS $function$
BEGIN
  RETURN public.vortex_calculate_automatic_promotion(
    p_store_id, p_customer_phone, p_items, p_delivery_fee,
    p_existing_delivery_discount, 'manual', NULL
  ) - 'customer_key_hash';
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_quote_manual_automatic_promotion(
  uuid, text, jsonb, numeric, numeric
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_quote_manual_automatic_promotion(
  uuid, text, jsonb, numeric, numeric
) TO authenticated;

COMMIT;
