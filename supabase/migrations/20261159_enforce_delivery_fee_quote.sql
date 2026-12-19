-- VORTEX FOOD
-- Ativa a proteção de gravação de delivery manual e público somente depois que
-- as RPCs de cotação, a Edge Function e os dois frontends estiverem atualizados.
-- Ordem: migrações 20261145, 47, 49, 50 e 53 -> Edge Function -> migrações 20261156, 20261158, 20261160, 20261161 e 20261162 -> frontends -> esta migração 20261159 por último.

BEGIN;

CREATE OR REPLACE FUNCTION public.vortex_require_secure_manual_delivery_quote()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $function$
DECLARE
  v_row jsonb;
  v_origin text;
  v_store_id uuid;
  v_order_id text;
  v_is_public_delivery boolean := false;
BEGIN
  v_row := to_jsonb(NEW);
  v_origin := COALESCE(v_row->>'channel', v_row->>'origin', '');

  -- A RPC pública define esta marca local somente enquanto chama a função-base
  -- validada; o KDS também precisa conter public_request_id para confirmar a origem.
  IF current_setting('vortex.public_delivery_checkout_validated', true) = '1' THEN
    v_is_public_delivery := true;
  END IF;

  -- Só intercepta os canais Delivery*. Origem de parceiros como iFood/99/Keeta
  -- continua seguindo o fluxo de integração próprio.
  IF lower(btrim(v_origin)) LIKE 'delivery%'
     AND v_origin NOT ILIKE '%ifood%'
     AND v_origin NOT ILIKE '%keeta%'
     AND v_origin NOT ILIKE '%99%' THEN
    IF v_origin ILIKE '%online%' THEN
      IF TG_TABLE_NAME = 'vortex_kds_orders' THEN
        v_is_public_delivery := NULLIF(v_row->>'public_request_id', '') IS NOT NULL;
      ELSE
        v_store_id := NULLIF(v_row->>'store_id', '')::uuid;
        v_order_id := v_row->>'id';
        SELECT EXISTS (
          SELECT 1
          FROM public.vortex_kds_orders AS k
          WHERE k.store_id = v_store_id
            AND k.id = v_order_id
            AND k.public_request_id IS NOT NULL
        ) INTO v_is_public_delivery;
      END IF;
    END IF;

    IF NOT v_is_public_delivery
       AND current_setting('vortex.delivery_fee_quote_validated', true) IS DISTINCT FROM '1' THEN
      RAISE EXCEPTION 'Pedidos de delivery precisam passar pelo checkout público ou pela validação segura da taxa.';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS vortex_sales_require_delivery_quote
  ON public.vortex_sales_history;
CREATE TRIGGER vortex_sales_require_delivery_quote
BEFORE INSERT ON public.vortex_sales_history
FOR EACH ROW
EXECUTE FUNCTION public.vortex_require_secure_manual_delivery_quote();

DROP TRIGGER IF EXISTS vortex_kds_require_delivery_quote
  ON public.vortex_kds_orders;
CREATE TRIGGER vortex_kds_require_delivery_quote
BEFORE INSERT ON public.vortex_kds_orders
FOR EACH ROW
EXECUTE FUNCTION public.vortex_require_secure_manual_delivery_quote();

REVOKE ALL ON FUNCTION public.vortex_require_secure_manual_delivery_quote()
  FROM PUBLIC, anon, authenticated;

COMMIT;
