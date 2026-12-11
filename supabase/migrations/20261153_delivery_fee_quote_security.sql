-- VORTEX FOOD
-- Protege a taxa e o repasse do delivery manual com cotação emitida pela Edge Function.
-- O cliente autenticado não pode inventar delivery_fee ou courier_due no RPC de criação.
-- NÃO executar até receber a confirmação de que o pacote completo está pronto.

BEGIN;

CREATE TABLE IF NOT EXISTS public.vortex_delivery_fee_quotes (
  id uuid PRIMARY KEY,
  store_id uuid NOT NULL REFERENCES public.vortex_stores(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  address_hash text NOT NULL,
  quote_status text NOT NULL DEFAULT 'pending'
    CHECK (quote_status IN ('pending', 'ready', 'not_configured')),
  subtotal numeric(12,2) NOT NULL DEFAULT 0 CHECK (subtotal >= 0),
  delivery_fee numeric(12,2) NOT NULL DEFAULT 0 CHECK (delivery_fee >= 0),
  delivery_discount numeric(12,2) NOT NULL DEFAULT 0 CHECK (delivery_discount >= 0),
  courier_due numeric(12,2) CHECK (courier_due IS NULL OR courier_due >= 0),
  distance_km numeric(10,2) CHECK (distance_km IS NULL OR distance_km >= 0),
  expires_at timestamptz NOT NULL,
  consumed_at timestamptz,
  order_id text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_vortex_delivery_fee_quotes_expiration
  ON public.vortex_delivery_fee_quotes (store_id, expires_at);

CREATE INDEX IF NOT EXISTS idx_vortex_delivery_fee_quotes_order
  ON public.vortex_delivery_fee_quotes (store_id, order_id)
  WHERE order_id IS NOT NULL;

ALTER TABLE public.vortex_delivery_fee_quotes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.vortex_delivery_fee_quotes FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.vortex_delivery_fee_quotes TO service_role;

-- A cotação é vinculada à loja, ao usuário, ao endereço e aos valores calculados
-- no servidor. O consumo ocorre na mesma transação da venda e do pedido KDS.
CREATE OR REPLACE FUNCTION public.rpc_create_manual_delivery_order_with_quote(
  p_store_id uuid,
  p_sale jsonb,
  p_order jsonb,
  p_coupon_code text,
  p_quote_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions, auth
AS $function$
DECLARE
  v_quote public.vortex_delivery_fee_quotes%ROWTYPE;
  v_existing_sale public.vortex_sales_history%ROWTYPE;
  v_existing_order public.vortex_kds_orders%ROWTYPE;
  v_has_sale boolean := false;
  v_has_order boolean := false;
  v_order_id text;
  v_address text;
  v_subtotal numeric(12,2);
  v_consumed_quote_id uuid;
  v_sale_subtotal numeric(12,2);
  v_order_subtotal numeric(12,2);
  v_sale_fee numeric(12,2);
  v_order_fee numeric(12,2);
  v_base_discount numeric(12,2);
  v_sale_courier_due numeric(12,2);
  v_order_courier_due numeric(12,2);
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.vortex_user_has_store_access(p_store_id)
     OR NOT public.vortex_user_has_permission(p_store_id, 'delivery.manage') THEN
    RAISE EXCEPTION 'Acesso não autorizado para registrar delivery.';
  END IF;

  IF jsonb_typeof(p_sale) IS DISTINCT FROM 'object'
     OR jsonb_typeof(p_order) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Dados da venda ou do pedido inválidos.';
  END IF;

  v_order_id := NULLIF(btrim(p_sale->>'id'), '');
  IF v_order_id IS NULL
     OR v_order_id IS DISTINCT FROM NULLIF(btrim(p_order->>'id'), '') THEN
    RAISE EXCEPTION 'Os identificadores da venda e do pedido precisam ser iguais.';
  END IF;

  -- Se a primeira tentativa gravou tudo mas a resposta se perdeu, devolve os
  -- valores efetivamente salvos. Não recalcula a taxa nem cria uma segunda venda.
  SELECT * INTO v_existing_sale
  FROM public.vortex_sales_history
  WHERE store_id = p_store_id AND id = v_order_id;
  v_has_sale := FOUND;

  SELECT * INTO v_existing_order
  FROM public.vortex_kds_orders
  WHERE store_id = p_store_id AND id = v_order_id;
  v_has_order := FOUND;

  IF v_has_sale OR v_has_order THEN
    IF NOT v_has_sale OR NOT v_has_order THEN
      RAISE EXCEPTION 'Foi encontrado um registro parcial deste pedido. Não será criada uma duplicata.';
    END IF;

    IF lower(COALESCE(v_existing_sale.status, '')) IN ('cancelled', 'canceled')
       OR lower(COALESCE(v_existing_sale.financial_status, '')) = 'reversed'
       OR lower(COALESCE(v_existing_order.status, '')) IN ('cancelled', 'canceled') THEN
      RAISE EXCEPTION 'Este pedido já foi cancelado. Atualize a tela antes de criar outro.';
    END IF;

    IF v_existing_sale.client IS DISTINCT FROM left(COALESCE(p_sale->>'client', ''), 180)
       OR v_existing_sale.channel IS DISTINCT FROM left(COALESCE(p_sale->>'channel', ''), 80)
       OR v_existing_sale.pay_method IS DISTINCT FROM left(COALESCE(p_sale->>'pay_method', p_sale->>'payment', ''), 80)
       OR v_existing_sale.date IS DISTINCT FROM COALESCE(NULLIF(p_sale->>'date', '')::date, current_date)
       OR v_existing_sale.time IS DISTINCT FROM COALESCE(p_sale->>'time', '')
       OR v_existing_sale.items IS DISTINCT FROM COALESCE(p_sale->'items', '[]'::jsonb)
       OR v_existing_sale.coupon_code IS DISTINCT FROM NULLIF(upper(btrim(COALESCE(p_coupon_code, ''))), '')
       OR v_existing_order.client IS DISTINCT FROM left(COALESCE(p_order->>'client', ''), 180)
       OR v_existing_order.origin IS DISTINCT FROM left(COALESCE(p_order->>'origin', ''), 80)
       OR v_existing_order.address IS DISTINCT FROM left(COALESCE(p_order->>'address', ''), 500)
       OR v_existing_order.payment IS DISTINCT FROM left(COALESCE(p_order->>'payment', p_order->>'payMethod', ''), 80)
       OR v_existing_order.cashgiven IS DISTINCT FROM COALESCE(
         NULLIF(COALESCE(p_order->>'cashGiven', p_order->>'cashgiven'), '')::numeric, 0
       )
       OR v_existing_order.date IS DISTINCT FROM COALESCE(NULLIF(p_order->>'date', '')::date, current_date)
       OR v_existing_order.time IS DISTINCT FROM left(COALESCE(p_order->>'time', ''), 20)
       OR v_existing_order.items IS DISTINCT FROM COALESCE(p_order->'items', '[]'::jsonb)
       OR v_existing_order.observation IS DISTINCT FROM left(COALESCE(p_order->>'observation', ''), 2000) THEN
      RAISE EXCEPTION 'Este identificador já pertence a outro pedido. O registro existente foi preservado.';
    END IF;

    IF p_quote_id IS NOT NULL THEN
      v_address := regexp_replace(btrim(COALESCE(p_order->>'address', '')), '[[:space:]]+', ' ', 'g');
      v_subtotal := COALESCE(NULLIF(p_order->>'subtotal', '')::numeric, 0);
      -- Em uma repetição idempotente, a cotação já deve estar consumida
      -- pelo mesmo pedido. Não tentar consumi-la novamente.
      IF NOT EXISTS (
        SELECT 1
        FROM public.vortex_delivery_fee_quotes
        WHERE id = p_quote_id
          AND store_id = p_store_id
          AND user_id = auth.uid()
          AND quote_status IN ('ready', 'not_configured')
          AND consumed_at IS NOT NULL
          AND order_id = v_order_id
          AND address_hash = encode(digest(v_address, 'sha256'), 'hex')
          AND round(subtotal, 2) = round(v_subtotal, 2)
      ) THEN
        RAISE EXCEPTION 'A cotação informada não pertence a este pedido já registrado.';
      END IF;
    END IF;

    RETURN jsonb_build_object(
      'success', true,
      'idempotent', true,
      'sale_status', v_existing_sale.status,
      'order_status', v_existing_order.status,
      'sale', jsonb_build_object('success', true, 'sale_id', v_order_id, 'idempotent', true),
      'order', jsonb_build_object('success', true, 'order_id', v_order_id, 'idempotent', true),
      'financials', jsonb_build_object(
        'subtotal', COALESCE(v_existing_sale.subtotal, 0),
        'product_discount', COALESCE(v_existing_sale.discount, 0),
        'delivery_fee', COALESCE(v_existing_sale.delivery_fee, 0),
        'delivery_discount', COALESCE(v_existing_sale.delivery_discount, 0),
        'total', COALESCE(v_existing_sale.total, 0),
        'courier_due', v_existing_sale.courier_due
      ),
      'coupon_code', v_existing_sale.coupon_code,
      'coupon_type', v_existing_sale.coupon_type,
      'promotion_id', v_existing_sale.promotion_id,
      'promotion_name', v_existing_sale.promotion_name
    );
  END IF;

  IF p_quote_id IS NULL THEN
    RAISE EXCEPTION 'A cotação da taxa de entrega não foi validada. Atualize o endereço e tente novamente.';
  END IF;

  SELECT * INTO v_quote
  FROM public.vortex_delivery_fee_quotes
  WHERE id = p_quote_id
    AND store_id = p_store_id
    AND user_id = auth.uid()
  FOR UPDATE;

  IF NOT FOUND
     OR v_quote.quote_status NOT IN ('ready', 'not_configured')
     OR v_quote.expires_at <= now()
     OR v_quote.consumed_at IS NOT NULL THEN
    RAISE EXCEPTION 'A cotação da entrega expirou, já foi utilizada ou não é válida. Calcule novamente.';
  END IF;

  v_address := regexp_replace(btrim(COALESCE(p_order->>'address', '')), '[[:space:]]+', ' ', 'g');
  IF v_address = ''
     OR encode(digest(v_address, 'sha256'), 'hex') IS DISTINCT FROM v_quote.address_hash THEN
    RAISE EXCEPTION 'O endereço mudou depois do cálculo da taxa. Atualize a cotação antes de registrar.';
  END IF;

  v_sale_subtotal := COALESCE(NULLIF(p_sale->>'subtotal', '')::numeric, 0);
  v_order_subtotal := COALESCE(NULLIF(p_order->>'subtotal', '')::numeric, 0);
  v_sale_fee := COALESCE(
    NULLIF(p_sale->>'delivery_fee', '')::numeric,
    NULLIF(p_sale->>'deliveryFee', '')::numeric,
    0
  );
  v_order_fee := COALESCE(
    NULLIF(p_order->>'delivery_fee', '')::numeric,
    NULLIF(p_order->>'deliveryFee', '')::numeric,
    0
  );
  v_base_discount := COALESCE(
    NULLIF(p_sale->>'base_delivery_discount', '')::numeric,
    NULLIF(p_sale->>'baseDeliveryDiscount', '')::numeric,
    0
  );
  v_sale_courier_due := NULLIF(
    COALESCE(p_sale->>'courier_due', p_sale->>'courierDue'), ''
  )::numeric;
  v_order_courier_due := NULLIF(
    COALESCE(p_order->>'courier_due', p_order->>'courierDue'), ''
  )::numeric;

  IF round(v_sale_subtotal, 2) IS DISTINCT FROM round(v_quote.subtotal, 2)
     OR round(v_order_subtotal, 2) IS DISTINCT FROM round(v_quote.subtotal, 2)
     OR round(v_sale_fee, 2) IS DISTINCT FROM round(v_quote.delivery_fee, 2)
     OR round(v_order_fee, 2) IS DISTINCT FROM round(v_quote.delivery_fee, 2)
     OR round(v_base_discount, 2) IS DISTINCT FROM round(v_quote.delivery_discount, 2)
     OR round(v_sale_courier_due, 2) IS DISTINCT FROM round(v_quote.courier_due, 2)
     OR round(v_order_courier_due, 2) IS DISTINCT FROM round(v_quote.courier_due, 2) THEN
    RAISE EXCEPTION 'Os valores da taxa ou do repasse foram alterados depois da cotação. Calcule novamente.';
  END IF;

  UPDATE public.vortex_delivery_fee_quotes
  SET consumed_at = now(), order_id = v_order_id
  WHERE id = p_quote_id
    AND store_id = p_store_id
    AND user_id = auth.uid()
    AND consumed_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Esta cotação já foi utilizada em outro pedido.';
  END IF;

  -- Autoriza as duas gravações internas somente durante esta transação validada.
  PERFORM set_config('vortex.delivery_fee_quote_validated', '1', true);

  RETURN public.rpc_create_manual_delivery_order(
    p_store_id, p_sale, p_order, p_coupon_code
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_create_manual_delivery_order_with_quote(
  uuid, jsonb, jsonb, text, uuid
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_create_manual_delivery_order_with_quote(
  uuid, jsonb, jsonb, text, uuid
) TO authenticated, service_role;

-- A aplicação gradual é intencional: a migração 20261157 ativa os gatilhos
-- de bloqueio somente depois que a Edge Function e o novo front-end estiverem publicados.

-- Permite cotação anônima exclusivamente para o checkout público, sem misturar
-- essas cotações com as emitidas por funcionários autenticados.
ALTER TABLE public.vortex_delivery_fee_quotes
  ALTER COLUMN user_id DROP NOT NULL,
  ADD COLUMN IF NOT EXISTS quote_channel text NOT NULL DEFAULT 'manual'
    CHECK (quote_channel IN ('manual', 'public')),
  ADD COLUMN IF NOT EXISTS public_request_id uuid,
  ADD COLUMN IF NOT EXISTS customer_phone_hash text,
  ADD COLUMN IF NOT EXISTS items_hash text;

ALTER TABLE public.vortex_delivery_fee_quotes
  ADD CONSTRAINT vortex_delivery_fee_quotes_channel_identity_check
  CHECK (
    (quote_channel = 'manual' AND user_id IS NOT NULL
      AND public_request_id IS NULL AND customer_phone_hash IS NULL)
    OR
    (quote_channel = 'public' AND user_id IS NULL
      AND public_request_id IS NOT NULL
      AND customer_phone_hash IS NOT NULL
      AND customer_phone_hash ~ '^[0-9a-f]{64}
  );

CREATE INDEX IF NOT EXISTS idx_vortex_delivery_fee_quotes_public_request
  ON public.vortex_delivery_fee_quotes (store_id, public_request_id)
  WHERE quote_channel = 'public';

-- A Edge Function usa esta RPC com service_role; o navegador não recebe
-- permissão para consultar nem alterar a tabela interna de rate limit.
CREATE OR REPLACE FUNCTION public.rpc_allow_public_delivery_fee_quote(
  p_store_id uuid,
  p_customer_phone_hash text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $function$
BEGIN
  IF p_store_id IS NULL
     OR p_customer_phone_hash IS NULL
     OR p_customer_phone_hash !~ '^[0-9a-f]{64}
     OR NOT public.rpc_get_public_delivery_enabled(p_store_id) THEN
    RETURN false;
  END IF;

  RETURN public.vortex_public_rate_limit_allow(
    p_store_id, 'delivery-fee-quote:store', 300, 60
  ) AND public.vortex_public_rate_limit_allow(
    p_store_id, 'delivery-fee-quote:phone:' || p_customer_phone_hash, 5, 60
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_allow_public_delivery_fee_quote(uuid, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_allow_public_delivery_fee_quote(uuid, text)
  TO service_role;

COMMIT;)
  );

CREATE INDEX IF NOT EXISTS idx_vortex_delivery_fee_quotes_public_request
  ON public.vortex_delivery_fee_quotes (store_id, public_request_id)
  WHERE quote_channel = 'public';

-- A Edge Function usa esta RPC com service_role; o navegador não recebe
-- permissão para consultar nem alterar a tabela interna de rate limit.
CREATE OR REPLACE FUNCTION public.rpc_allow_public_delivery_fee_quote(
  p_store_id uuid,
  p_customer_phone_hash text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $function$
BEGIN
  IF p_store_id IS NULL
     OR p_customer_phone_hash !~ '^[0-9a-f]{64}$'
     OR NOT public.rpc_get_public_delivery_enabled(p_store_id) THEN
    RETURN false;
  END IF;

  RETURN public.vortex_public_rate_limit_allow(
    p_store_id, 'delivery-fee-quote:store', 300, 60
  ) AND public.vortex_public_rate_limit_allow(
    p_store_id, 'delivery-fee-quote:phone:' || p_customer_phone_hash, 5, 60
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_allow_public_delivery_fee_quote(uuid, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_allow_public_delivery_fee_quote(uuid, text)
  TO service_role;

COMMIT;
     OR NOT public.rpc_get_public_delivery_enabled(p_store_id) THEN
    RETURN false;
  END IF;

  RETURN public.vortex_public_rate_limit_allow(
    p_store_id, 'delivery-fee-quote:store', 300, 60
  ) AND public.vortex_public_rate_limit_allow(
    p_store_id, 'delivery-fee-quote:phone:' || p_customer_phone_hash, 5, 60
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_allow_public_delivery_fee_quote(uuid, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_allow_public_delivery_fee_quote(uuid, text)
  TO service_role;

COMMIT;)
  );

CREATE INDEX IF NOT EXISTS idx_vortex_delivery_fee_quotes_public_request
  ON public.vortex_delivery_fee_quotes (store_id, public_request_id)
  WHERE quote_channel = 'public';

-- A Edge Function usa esta RPC com service_role; o navegador não recebe
-- permissão para consultar nem alterar a tabela interna de rate limit.
CREATE OR REPLACE FUNCTION public.rpc_allow_public_delivery_fee_quote(
  p_store_id uuid,
  p_customer_phone_hash text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $function$
BEGIN
  IF p_store_id IS NULL
     OR p_customer_phone_hash !~ '^[0-9a-f]{64}$'
     OR NOT public.rpc_get_public_delivery_enabled(p_store_id) THEN
    RETURN false;
  END IF;

  RETURN public.vortex_public_rate_limit_allow(
    p_store_id, 'delivery-fee-quote:store', 300, 60
  ) AND public.vortex_public_rate_limit_allow(
    p_store_id, 'delivery-fee-quote:phone:' || p_customer_phone_hash, 5, 60
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_allow_public_delivery_fee_quote(uuid, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_allow_public_delivery_fee_quote(uuid, text)
  TO service_role;

COMMIT;