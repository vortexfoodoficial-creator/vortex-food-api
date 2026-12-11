-- VORTEX FOOD

BEGIN;

-- Motor central de promoções automáticas: primeira compra, aniversário,
-- agenda, pedido mínimo, fidelidade e canal. Cupons informados pelo cliente
-- têm prioridade; não acumulamos uma promoção automática com um cupom.
-- NÃO executar até receber a confirmação de que o pacote de migrações está pronto.


ALTER TABLE public.vortex_sales_history
  ADD COLUMN IF NOT EXISTS promotion_id text,
  ADD COLUMN IF NOT EXISTS promotion_name text,
  ADD COLUMN IF NOT EXISTS customer_phone text;

ALTER TABLE public.vortex_kds_orders
  ADD COLUMN IF NOT EXISTS promotion_id text,
  ADD COLUMN IF NOT EXISTS promotion_name text;

CREATE OR REPLACE FUNCTION public.vortex_calculate_automatic_promotion(
  p_store_id uuid,
  p_customer_phone text,
  p_items jsonb,
  p_delivery_fee numeric,
  p_existing_delivery_discount numeric DEFAULT 0,
  p_channel text DEFAULT 'manual',
  p_order_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions
AS $function$
DECLARE
  v_promotions jsonb;
  v_customers jsonb;
  v_customer jsonb;
  v_customer_phone text;
  v_birthdate date;
  v_promo jsonb;
  v_phone text;
  v_customer_hash text;
  v_previous_orders bigint := 0;
  v_birthday_match boolean := false;
  v_subtotal numeric(12,2) := 0;
  v_delivery_fee numeric(12,2) := greatest(0, COALESCE(p_delivery_fee, 0));
  v_now_local timestamp := now() AT TIME ZONE 'America/Sao_Paulo';
  v_day integer;
  v_schedule_day integer;
  v_time time;
  v_type text;
  v_scope text;
  v_benefit text;
  v_min_order numeric(12,2);
  v_value numeric(12,2);
  v_order_count integer;
  v_days text;
  v_time_start time;
  v_time_end time;
  v_product_discount numeric(12,2);
  v_delivery_discount numeric(12,2);
  v_candidate_saving numeric(12,2);
  v_best_saving numeric(12,2) := 0;
  v_best_id text;
  v_best_name text;
  v_best_benefit text;
  v_best_product_discount numeric(12,2) := 0;
  v_best_delivery_discount numeric(12,2) := greatest(0, COALESCE(p_existing_delivery_discount, 0));
  v_item jsonb;
  v_qty integer;
  v_price numeric(12,2);
  v_start timestamp;
  v_end timestamp;
  v_order_id text := NULLIF(btrim(COALESCE(p_order_id, '')), '');
  v_promotion_metric numeric(12,2);
  v_tier jsonb;
  v_tier_threshold numeric(12,2);
  v_tier_discount_value numeric(12,2);
  v_best_tier_threshold numeric(12,2);
BEGIN
  IF p_store_id IS NULL OR jsonb_typeof(p_items) IS DISTINCT FROM 'array'
     OR p_channel NOT IN ('manual', 'digital') THEN
    RAISE EXCEPTION 'Dados inválidos para validar promoção automática.';
  END IF;

  IF p_channel = 'manual' THEN
    IF NOT public.vortex_user_has_store_access(p_store_id)
       OR NOT public.vortex_user_has_permission(p_store_id, 'delivery.manage') THEN
      RAISE EXCEPTION 'Acesso não autorizado para validar promoção automática.';
    END IF;
  ELSIF NOT public.rpc_get_public_delivery_enabled(p_store_id) THEN
    RAISE EXCEPTION 'O cardápio digital deste estabelecimento não está habilitado.';
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
  LOOP
    v_qty := COALESCE(NULLIF(v_item->>'qty', '')::integer,
                      NULLIF(v_item->>'quantity', '')::integer, 0);
    v_price := COALESCE(NULLIF(v_item->>'price', '')::numeric, 0);
    IF v_qty < 1 OR v_qty > 100 OR v_price < 0 THEN
      RAISE EXCEPTION 'Há um item inválido ao calcular a promoção.';
    END IF;
    v_subtotal := v_subtotal + round(v_price * v_qty, 2);
  END LOOP;
  v_subtotal := round(v_subtotal, 2);

  v_phone := regexp_replace(COALESCE(p_customer_phone, ''), '\D', '', 'g');
  IF length(v_phone) IN (12, 13) AND left(v_phone, 2) = '55' THEN
    v_phone := substr(v_phone, 3);
  END IF;
  v_customer_hash := CASE
    WHEN length(v_phone) >= 10 THEN encode(digest(v_phone, 'sha256'), 'hex')
    ELSE NULL
  END;

  IF length(v_phone) >= 10 THEN
    SELECT count(*) INTO v_previous_orders
    FROM public.vortex_sales_history AS s
    CROSS JOIN LATERAL (
      SELECT regexp_replace(
        COALESCE(
          NULLIF(s.customer_phone, ''),
          regexp_replace(COALESCE(s.client, ''), '^.*\(([^()]*)\)
    ) AS phone
    WHERE s.store_id = p_store_id
      AND CASE
        WHEN length(phone.digits) IN (12, 13) AND left(phone.digits, 2) = '55'
          THEN substr(phone.digits, 3)
        ELSE phone.digits
      END = v_phone
      AND (v_order_id IS NULL OR s.id <> v_order_id)
      AND lower(COALESCE(s.status, '')) IN ('completed', 'finished')
      AND lower(COALESCE(s.financial_status, 'paid')) <> 'reversed'
      -- Pedidos cujos itens foram todos concedidos no KDS não contam como compra.
      AND NOT EXISTS (
        SELECT 1
        FROM public.vortex_kds_orders AS k
        WHERE k.store_id = s.store_id
          AND k.id = s.id
          AND CASE
            WHEN jsonb_typeof(k.items) = 'array' THEN jsonb_array_length(k.items) > 0
            ELSE false
          END
          AND NOT EXISTS (
            SELECT 1
            FROM jsonb_array_elements(
              CASE WHEN jsonb_typeof(k.items) = 'array' THEN k.items ELSE '[]'::jsonb END
            ) AS item(value)
            WHERE COALESCE(item.value->>'billingStatus', 'charge') <> 'waive'
          )
      );

    SELECT data INTO v_customers
    FROM public.vortex_store_documents
    WHERE store_id = p_store_id AND document_key = 'customers';

    IF jsonb_typeof(v_customers) = 'array' THEN
      FOR v_customer IN SELECT value FROM jsonb_array_elements(v_customers)
      LOOP
        BEGIN
          v_customer_phone := regexp_replace(COALESCE(v_customer->>'phone', ''), '\D', '', 'g');
          IF length(v_customer_phone) IN (12, 13) AND left(v_customer_phone, 2) = '55' THEN
            v_customer_phone := substr(v_customer_phone, 3);
          END IF;
          IF v_customer_phone = v_phone
             AND NULLIF(v_customer->>'birthdate', '') IS NOT NULL THEN
            v_birthdate := (v_customer->>'birthdate')::date;
            IF extract(month FROM v_birthdate) = extract(month FROM v_now_local)
               AND extract(day FROM v_birthdate) = extract(day FROM v_now_local) THEN
              v_birthday_match := true;
              EXIT;
            END IF;
          END IF;
        EXCEPTION WHEN OTHERS THEN
          -- Um cadastro de cliente com data inválida não derruba o checkout.
          CONTINUE;
        END;
      END LOOP;
    END IF;
  END IF;

  -- Bloqueia alterações concorrentes do documento de promoções durante a avaliação.
  SELECT data INTO v_promotions
  FROM public.vortex_store_documents
  WHERE store_id = p_store_id AND document_key = 'promotions'
  FOR UPDATE;

  IF jsonb_typeof(v_promotions) IS DISTINCT FROM 'array' THEN
    RETURN jsonb_build_object(
      'success', true, 'promotion_applied', false,
      'subtotal', v_subtotal, 'product_discount', 0,
      'delivery_fee', v_delivery_fee,
      'delivery_discount', greatest(0, COALESCE(p_existing_delivery_discount, 0)),
      'total', greatest(0, round(v_subtotal + v_delivery_fee - COALESCE(p_existing_delivery_discount, 0), 2))
    );
  END IF;

  v_day := extract(dow FROM v_now_local)::integer;
  v_time := v_now_local::time;

  FOR v_promo IN SELECT value FROM jsonb_array_elements(v_promotions)
  LOOP
    -- Uma regra inválida não pode derrubar o checkout; apenas esta promoção é ignorada.
    BEGIN
    -- Documento de promoções é JSON editável: não faça cast booleano de conteúdo inválido.
    IF lower(btrim(COALESCE(v_promo->>'active', 'false'))) <> 'true' THEN
      CONTINUE;
    END IF;

    v_scope := COALESCE(NULLIF(v_promo->>'channel', ''), 'both');
    IF v_scope NOT IN ('both', p_channel, 'delivery') THEN
      CONTINUE;
    END IF;

    IF NULLIF(v_promo->>'startsAt', '') IS NOT NULL THEN
      v_start := (v_promo->>'startsAt')::timestamp;
      IF v_start AT TIME ZONE 'America/Sao_Paulo' > now() THEN CONTINUE; END IF;
    END IF;
    IF NULLIF(v_promo->>'endsAt', '') IS NOT NULL THEN
      v_end := (v_promo->>'endsAt')::timestamp;
      IF v_end AT TIME ZONE 'America/Sao_Paulo' <= now() THEN CONTINUE; END IF;
    END IF;

    v_type := COALESCE(v_promo->>'type', '');
    v_min_order := COALESCE(NULLIF(v_promo->>'minOrder', '')::numeric, 0);
    IF v_subtotal < v_min_order THEN CONTINUE; END IF;

    IF v_type = 'first_purchase' AND (length(v_phone) < 10 OR v_previous_orders <> 0) THEN
      -- Sem telefone verificável não é possível garantir que seja a primeira compra.
      CONTINUE;
    ELSIF v_type = 'birthday' AND NOT v_birthday_match THEN
      CONTINUE;
    ELSIF v_type = 'minimum_order' AND (v_min_order <= 0 OR v_subtotal < v_min_order) THEN
      CONTINUE;
    ELSIF v_type = 'loyalty' THEN
      v_order_count := greatest(1, COALESCE(NULLIF(v_promo->>'orderCount', '')::integer, 1));
      IF mod(v_previous_orders + 1, v_order_count) <> 0 THEN
        CONTINUE;
      END IF;
    ELSIF v_type = 'schedule' THEN
      v_days := btrim(COALESCE(v_promo->>'days', ''));
      -- Uma configuração de dias malformada não pode derrubar o checkout inteiro.
      IF v_days <> '' AND EXISTS (
        SELECT 1 FROM regexp_split_to_table(v_days, ',') AS configured_day(value)
        WHERE btrim(configured_day.value) !~ '^[0-6]$'
      ) THEN
        CONTINUE;
      END IF;
      IF v_days = '' AND NULLIF(v_promo->>'timeStart', '') IS NULL
         AND NULLIF(v_promo->>'timeEnd', '') IS NULL THEN
        CONTINUE;
      END IF;
      v_time_start := NULLIF(v_promo->>'timeStart', '')::time;
      v_time_end := NULLIF(v_promo->>'timeEnd', '')::time;
      v_schedule_day := v_day;
      -- Em uma faixa que atravessa a meia-noite, a madrugada pertence
      -- ao dia em que o horário começou (ex.: sexta 22h até sábado 2h).
      IF v_days <> ''
         AND v_time_start IS NOT NULL
         AND v_time_end IS NOT NULL
         AND v_time_start > v_time_end
         AND v_time <= v_time_end THEN
        v_schedule_day := (v_day + 6) % 7;
      END IF;
      IF v_days <> '' AND NOT EXISTS (
        SELECT 1 FROM regexp_split_to_table(v_days, ',') AS d(value)
        WHERE btrim(d.value) = v_schedule_day::text
      ) THEN
        CONTINUE;
      END IF;
      IF v_time_start IS NOT NULL AND v_time_end IS NOT NULL THEN
        IF v_time_start <= v_time_end THEN
          IF v_time < v_time_start OR v_time > v_time_end THEN CONTINUE; END IF;
        ELSE
          IF v_time < v_time_start AND v_time > v_time_end THEN CONTINUE; END IF;
        END IF;
      ELSIF v_time_start IS NOT NULL AND v_time < v_time_start THEN
        CONTINUE;
      ELSIF v_time_end IS NOT NULL AND v_time > v_time_end THEN
        CONTINUE;
      END IF;
    ELSIF v_type = 'combo' THEN
      IF jsonb_typeof(v_promo->'productIds') IS DISTINCT FROM 'array' THEN
        CONTINUE;
      END IF;
      IF jsonb_array_length(v_promo->'productIds') = 0 THEN
        CONTINUE;
      END IF;
      IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements_text(v_promo->'productIds') AS required_product(product_id)
        WHERE btrim(required_product.product_id) = ''
           OR NOT EXISTS (
             SELECT 1
             FROM jsonb_array_elements(p_items) AS cart_item(value)
             WHERE COALESCE(
               cart_item.value->>'productId',
               cart_item.value->>'product_id',
               cart_item.value->>'id'
             ) = btrim(required_product.product_id)
           )
      ) THEN
        CONTINUE;
      END IF;
    ELSIF v_type IN ('order_tier', 'quantity_tier') THEN
      IF jsonb_typeof(v_promo->'tiers') IS DISTINCT FROM 'array' THEN
        CONTINUE;
      END IF;
      IF v_type = 'order_tier' THEN
        v_promotion_metric := v_subtotal;
      ELSE
        SELECT COALESCE(sum(COALESCE(
          NULLIF(item.value->>'qty', '')::integer,
          NULLIF(item.value->>'quantity', '')::integer, 0
        )), 0)::numeric
        INTO v_promotion_metric
        FROM jsonb_array_elements(p_items) AS item(value);
      END IF;
      v_best_tier_threshold := 0;
      v_tier_discount_value := NULL;
      FOR v_tier IN SELECT value FROM jsonb_array_elements(v_promo->'tiers')
      LOOP
        v_tier_threshold := COALESCE(NULLIF(v_tier->>'threshold', '')::numeric, 0);
        IF v_tier_threshold > 0
           AND v_tier_threshold <= v_promotion_metric
           AND v_tier_threshold > v_best_tier_threshold THEN
          v_best_tier_threshold := v_tier_threshold;
          v_tier_discount_value := NULLIF(v_tier->>'value', '')::numeric;
        END IF;
      END LOOP;
      IF v_tier_discount_value IS NULL OR v_tier_discount_value <= 0 THEN
        CONTINUE;
      END IF;
    ELSIF v_type = 'channel' THEN
      -- O escopo já foi validado acima: manual, digital, delivery ou ambos.
      NULL;
    ELSE
      CONTINUE;
    END IF;

    v_benefit := COALESCE(v_promo->>'benefit', 'percent');
    v_value := COALESCE(NULLIF(v_promo->>'value', '')::numeric, 0);
    IF v_type IN ('order_tier', 'quantity_tier') THEN
      v_value := v_tier_discount_value;
    END IF;
    IF v_benefit IN ('percent', 'fixed', 'delivery_percent', 'delivery_fixed') AND v_value <= 0 THEN
      CONTINUE;
    END IF;
    v_product_discount := 0;
    v_delivery_discount := greatest(0, COALESCE(p_existing_delivery_discount, 0));

    IF v_benefit = 'percent' THEN
      v_product_discount := round(least(v_subtotal, v_subtotal * least(v_value, 100) / 100), 2);
    ELSIF v_benefit = 'fixed' THEN
      v_product_discount := round(least(v_subtotal, v_value), 2);
    ELSIF v_benefit = 'delivery_percent' THEN
      IF v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        CONTINUE;
      END IF;
      v_delivery_discount := round(
        COALESCE(p_existing_delivery_discount, 0)
        + (v_delivery_fee - COALESCE(p_existing_delivery_discount, 0))
          * least(v_value, 100) / 100, 2
      );
    ELSIF v_benefit = 'delivery_fixed' THEN
      IF v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        CONTINUE;
      END IF;
      v_delivery_discount := round(least(
        v_delivery_fee,
        COALESCE(p_existing_delivery_discount, 0) + v_value
      ), 2);
    ELSIF v_benefit = 'free_delivery' THEN
      -- A entrega grátis também pode ser aplicada no checkout público após a cotação segura da taxa.
      IF v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        CONTINUE;
      END IF;
      v_delivery_discount := v_delivery_fee;
    ELSE
      CONTINUE;
    END IF;

    v_candidate_saving := round(v_product_discount
      + greatest(0, v_delivery_discount - COALESCE(p_existing_delivery_discount, 0)), 2);

    IF v_candidate_saving > v_best_saving THEN
      v_best_saving := v_candidate_saving;
      v_best_id := COALESCE(NULLIF(v_promo->>'id', ''), NULLIF(v_promo->>'name', ''));
      v_best_name := COALESCE(NULLIF(v_promo->>'name', ''), 'Promoção automática');
      v_best_benefit := v_benefit;
      v_best_product_discount := v_product_discount;
      v_best_delivery_discount := v_delivery_discount;
    END IF;
    EXCEPTION WHEN others THEN
      CONTINUE;
    END;
  END LOOP;

  IF v_best_id IS NULL OR v_best_saving <= 0 THEN
    RETURN jsonb_build_object(
      'success', true, 'promotion_applied', false,
      'subtotal', v_subtotal, 'product_discount', 0,
      'delivery_fee', v_delivery_fee,
      'delivery_discount', greatest(0, COALESCE(p_existing_delivery_discount, 0)),
      'total', greatest(0, round(v_subtotal + v_delivery_fee - COALESCE(p_existing_delivery_discount, 0), 2))
    );
  END IF;

  IF p_channel = 'manual' AND v_best_saving > 0
     AND NOT public.vortex_user_has_permission(p_store_id, 'pdv.discount') THEN
    RAISE EXCEPTION 'Seu perfil não tem permissão para aplicar o desconto desta promoção.';
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'promotion_applied', true,
    'promotion_id', v_best_id,
    'promotion_name', v_best_name,
    'benefit', v_best_benefit,
    'subtotal', v_subtotal,
    'product_discount', v_best_product_discount,
    'delivery_fee', v_delivery_fee,
    'delivery_discount', v_best_delivery_discount,
    'total', greatest(0, round(v_subtotal - v_best_product_discount + v_delivery_fee - v_best_delivery_discount, 2)),
    'customer_key_hash', v_customer_hash
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.vortex_calculate_automatic_promotion(
  uuid, text, jsonb, numeric, numeric, text, text
) FROM PUBLIC, anon, authenticated;

-- Recria o pedido manual como uma única transação: venda, KDS e benefício.
CREATE OR REPLACE FUNCTION public.rpc_create_manual_delivery_order(
  p_store_id uuid,
  p_sale jsonb,
  p_order jsonb,
  p_coupon_code text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions, auth
AS $function$
DECLARE
  v_sale jsonb := p_sale;
  v_order jsonb := p_order;
  v_quote jsonb;
  v_promo jsonb;
  v_items jsonb;
  v_catalog jsonb;
  v_item jsonb;
  v_product_id text;
  v_qty integer;
  v_catalog_price numeric(12,2);
  v_client_price numeric(12,2);
  v_order_id text;
  v_phone text;
  v_subtotal numeric(12,2);
  v_items_subtotal numeric(12,2);
  v_delivery_fee numeric(12,2);
  v_existing_delivery_discount numeric(12,2);
  v_product_discount numeric(12,2) := 0;
  v_delivery_discount numeric(12,2) := 0;
  v_total numeric(12,2);
  v_discount_id text;
  v_discount_code text;
  v_discount_kind text := 'coupon';
  v_coupon_code text;
  v_coupon_type text;
  v_promotion_id text;
  v_promotion_name text;
  v_hash text;
  v_sale_result jsonb;
  v_order_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.vortex_user_has_store_access(p_store_id)
     OR NOT public.vortex_user_has_permission(p_store_id, 'delivery.manage') THEN
    RAISE EXCEPTION 'Acesso não autorizado para registrar delivery.';
  END IF;
  IF jsonb_typeof(v_sale) IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_order) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Dados da venda ou do pedido inválidos.';
  END IF;

  v_order_id := NULLIF(btrim(COALESCE(v_sale->>'id', v_order->>'id')), '');
  IF v_order_id IS NULL OR v_order_id IS DISTINCT FROM NULLIF(btrim(v_order->>'id'), '') THEN
    RAISE EXCEPTION 'Os identificadores da venda e do pedido precisam ser iguais.';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext(p_store_id::text), hashtext(v_order_id));

  v_items := COALESCE(v_sale->'items', '[]'::jsonb);
  IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' OR jsonb_array_length(v_items) = 0 THEN
    RAISE EXCEPTION 'O pedido precisa conter ao menos um item válido.';
  END IF;
  IF v_items IS DISTINCT FROM COALESCE(v_order->'items', '[]'::jsonb) THEN
    RAISE EXCEPTION 'Os itens da venda e do pedido não correspondem.';
  END IF;

  -- Preços de delivery são conferidos no catálogo da própria loja.
  -- Não basta comparar o subtotal com os preços enviados pelo navegador:
  -- isso permitiria reduzir o preço de um item e pagar menos pela venda.
  SELECT data INTO v_catalog
  FROM public.vortex_store_documents
  WHERE store_id = p_store_id AND document_key = 'catalog';

  IF jsonb_typeof(v_catalog->'products') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'O catálogo de produtos da loja não está disponível.';
  END IF;

  v_items_subtotal := 0;
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_items)
  LOOP
    v_product_id := NULLIF(btrim(COALESCE(
      v_item->>'productId', v_item->>'product_id', v_item->>'id'
    )), '');
    v_qty := COALESCE(
      NULLIF(v_item->>'qty', '')::integer,
      NULLIF(v_item->>'quantity', '')::integer, 0
    );
    v_client_price := NULLIF(v_item->>'price', '')::numeric;

    SELECT NULLIF(product.value->>'price', '')::numeric
    INTO v_catalog_price
    FROM jsonb_array_elements(v_catalog->'products') AS product(value)
    WHERE product.value->>'id' = v_product_id
      AND COALESCE((product.value->>'active')::boolean, true) IS TRUE
    LIMIT 1;

    IF v_product_id IS NULL OR v_qty < 1 OR v_qty > 100
       OR v_catalog_price IS NULL OR v_catalog_price < 0
       OR v_client_price IS NULL
       OR round(v_client_price, 2) IS DISTINCT FROM round(v_catalog_price, 2) THEN
      RAISE EXCEPTION 'Um produto, quantidade ou preço do pedido não corresponde ao catálogo atualizado. Atualize o pedido e tente novamente.';
    END IF;

    v_items_subtotal := v_items_subtotal + round(v_catalog_price * v_qty, 2);
  END LOOP;
  v_items_subtotal := round(v_items_subtotal, 2);

  v_subtotal := round(COALESCE(NULLIF(v_sale->>'subtotal', '')::numeric, 0), 2);
  IF v_subtotal <> v_items_subtotal THEN
    RAISE EXCEPTION 'O subtotal informado não corresponde aos preços atuais do catálogo.';
  END IF;

  v_phone := regexp_replace(
    COALESCE(v_sale->>'customer_phone', v_sale->>'customerPhone', v_order->>'customer_phone', v_order->>'customerPhone', ''),
    '\D', '', 'g'
  );
  v_subtotal := COALESCE(NULLIF(v_sale->>'subtotal', '')::numeric, 0);
  v_delivery_fee := COALESCE(NULLIF(v_sale->>'delivery_fee', '')::numeric, NULLIF(v_sale->>'deliveryFee', '')::numeric, 0);
  v_existing_delivery_discount := COALESCE(NULLIF(v_sale->>'base_delivery_discount', '')::numeric, NULLIF(v_sale->>'baseDeliveryDiscount', '')::numeric, 0);

  IF NULLIF(btrim(COALESCE(p_coupon_code, '')), '') IS NOT NULL THEN
    v_quote := public.vortex_calculate_delivery_coupon(
      p_store_id, p_coupon_code, v_phone, v_items, v_delivery_fee,
      0, v_existing_delivery_discount, 'manual', v_order_id
    );
    IF COALESCE((v_quote->>'coupon_applied')::boolean, false) IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'O cupom não foi aplicado.';
    END IF;
    v_discount_kind := 'coupon';
    v_discount_id := v_quote->>'coupon_id';
    v_discount_code := v_quote->>'coupon_code';
    v_coupon_code := v_quote->>'coupon_code';
    v_coupon_type := v_quote->>'coupon_type';
    v_product_discount := COALESCE((v_quote->>'product_discount')::numeric, 0);
    v_delivery_discount := COALESCE((v_quote->>'delivery_discount')::numeric, 0);
    v_hash := NULLIF(v_quote->>'customer_key_hash', '');
  ELSE
    v_promo := public.vortex_calculate_automatic_promotion(
      p_store_id, v_phone, v_items, v_delivery_fee,
      v_existing_delivery_discount, 'manual', v_order_id
    );
    IF COALESCE((v_promo->>'promotion_applied')::boolean, false) THEN
      v_discount_kind := 'promotion';
      v_discount_id := v_promo->>'promotion_id';
      v_discount_code := v_promo->>'promotion_name';
      v_promotion_id := v_promo->>'promotion_id';
      v_promotion_name := v_promo->>'promotion_name';
      v_coupon_type := 'promotion:' || COALESCE(v_promo->>'benefit', 'discount');
      v_product_discount := COALESCE((v_promo->>'product_discount')::numeric, 0);
      v_delivery_discount := COALESCE((v_promo->>'delivery_discount')::numeric, 0);
      v_hash := NULLIF(v_promo->>'customer_key_hash', '');
    ELSE
      v_product_discount := 0;
      v_delivery_discount := v_existing_delivery_discount;
    END IF;
  END IF;

  v_total := greatest(0, round(v_subtotal - v_product_discount + v_delivery_fee - v_delivery_discount, 2));
  v_sale := v_sale || jsonb_build_object(
    'subtotal', v_subtotal, 'discount', v_product_discount,
    'delivery_fee', v_delivery_fee, 'delivery_discount', v_delivery_discount,
    'courier_due', COALESCE(v_sale->'courier_due', v_sale->'courierDue'),
    'total', v_total, 'coupon_code', v_coupon_code, 'coupon_type', v_coupon_type,
    'promotion_id', v_promotion_id, 'promotion_name', v_promotion_name
  );

  IF COALESCE(v_order->>'payment', v_order->>'payMethod', '') = 'Dinheiro' THEN
    IF COALESCE(NULLIF(v_order->>'cashGiven', '')::numeric, NULLIF(v_order->>'cashgiven', '')::numeric, 0) < v_total THEN
      RAISE EXCEPTION 'O valor em dinheiro informado é insuficiente para o total atualizado.';
    END IF;
    v_order := v_order || jsonb_build_object(
      'change', round(COALESCE(NULLIF(v_order->>'cashGiven', '')::numeric, NULLIF(v_order->>'cashgiven', '')::numeric, 0) - v_total, 2)
    );
  END IF;

  v_order := v_order || jsonb_build_object(
    'subtotal', v_subtotal, 'discount', v_product_discount,
    'delivery_fee', v_delivery_fee, 'delivery_discount', v_delivery_discount,
    'courier_due', COALESCE(v_sale->'courier_due', v_sale->'courierDue', v_order->'courier_due', v_order->'courierDue'),
    'cashgiven', COALESCE(v_order->'cashgiven', v_order->'cashGiven', '0'::jsonb),
    'total', v_total, 'coupon_code', v_coupon_code, 'coupon_type', v_coupon_type,
    'promotion_id', v_promotion_id, 'promotion_name', v_promotion_name
  );

  v_sale_result := public.rpc_create_sale(p_store_id, v_sale);
  IF v_phone <> '' THEN
    UPDATE public.vortex_sales_history
    SET customer_phone = v_phone
    WHERE store_id = p_store_id AND id = v_order_id;
  END IF;
  v_order_result := public.rpc_create_kds_order(p_store_id, v_order);
  IF COALESCE((v_sale_result->>'success')::boolean, false) IS DISTINCT FROM true
     OR COALESCE((v_order_result->>'success')::boolean, false) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Não foi possível confirmar venda e pedido juntos.';
  END IF;

  IF v_promotion_id IS NOT NULL THEN
    UPDATE public.vortex_sales_history
    SET promotion_id = v_promotion_id, promotion_name = v_promotion_name
    WHERE store_id = p_store_id AND id = v_order_id;
    UPDATE public.vortex_kds_orders
    SET promotion_id = v_promotion_id, promotion_name = v_promotion_name
    WHERE store_id = p_store_id AND id = v_order_id;
  END IF;

  IF v_discount_id IS NOT NULL THEN
    INSERT INTO public.vortex_discount_redemptions (
      store_id, discount_kind, discount_id, discount_code, order_id, channel,
      customer_key_hash, product_discount, delivery_discount
    ) VALUES (
      p_store_id, v_discount_kind, v_discount_id, v_discount_code, v_order_id, 'manual',
      v_hash, v_product_discount, v_delivery_discount
    )
    ON CONFLICT (store_id, order_id, discount_kind, discount_id) DO NOTHING;
  END IF;

  RETURN jsonb_build_object(
    'success', true, 'sale', v_sale_result, 'order', v_order_result,
    'financials', jsonb_build_object(
      'subtotal', v_subtotal, 'product_discount', v_product_discount,
      'delivery_fee', v_delivery_fee, 'delivery_discount', v_delivery_discount,
      'total', v_total, 'courier_due', COALESCE(v_sale->'courier_due', v_sale->'courierDue')
    ),
    'coupon_code', v_coupon_code,
    'coupon_type', v_coupon_type,
    'promotion_id', v_promotion_id,
    'promotion_name', v_promotion_name
  );
END;
$function$;

-- O calculador é interno: somente as RPCs SECURITY DEFINER podem invocá-lo.
-- Evita execução direta por anon/authenticated e exposição do hash do telefone.
REVOKE ALL ON FUNCTION public.vortex_calculate_automatic_promotion(
  uuid, text, jsonb, numeric, numeric, text, text
) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.rpc_create_manual_delivery_order(uuid, jsonb, jsonb, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_create_manual_delivery_order(uuid, jsonb, jsonb, text)
  TO authenticated;

-- O checkout público mantém a validação anterior e escolhe: cupom informado
-- ou melhor promoção automática elegível. Nunca acumula os dois benefícios.
CREATE OR REPLACE FUNCTION public.rpc_create_public_delivery_order(
  p_store_id uuid,
  p_client_name text,
  p_client_phone text,
  p_address text,
  p_payment text,
  p_cash_given numeric,
  p_observation text,
  p_items jsonb,
  p_request_id uuid,
  p_coupon_code text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions
AS $function$
DECLARE
  v_base_result jsonb;
  v_order_id text;
  v_code text := upper(btrim(COALESCE(p_coupon_code, '')));
  v_order public.vortex_kds_orders%ROWTYPE;
  v_sale public.vortex_sales_history%ROWTYPE;
  v_quote jsonb;
  v_promo jsonb;
  v_subtotal numeric(12,2);
  v_discount numeric(12,2);
  v_total numeric(12,2);
  v_discount_id text;
  v_discount_label text;
  v_discount_kind text;
  v_coupon_type text;
  v_promotion_id text;
  v_promotion_name text;
  v_hash text;
BEGIN
  -- A autorização temporária permite que os gatilhos de segurança reconheçam
  -- esta chamada como checkout público validado. A venda é inserida antes do KDS.
  PERFORM set_config('vortex.public_delivery_checkout_validated', '1', true);

  -- O checkout legado valida o dinheiro antes de conhecer o desconto. Para
  -- pagamentos em espécie, cria-se provisoriamente como Pix e o valor real é
  -- validado e gravado abaixo, depois do cálculo do benefício na mesma transação.
  v_base_result := public.rpc_create_public_delivery_order(
    p_store_id, p_client_name, p_client_phone, p_address,
    CASE WHEN p_payment = 'Dinheiro' THEN 'Pix' ELSE p_payment END,
    CASE WHEN p_payment = 'Dinheiro' THEN 0 ELSE p_cash_given END,
    p_observation, p_items, p_request_id
  );

  v_order_id := NULLIF(v_base_result->>'order_id', '');
  IF v_order_id IS NULL THEN
    RAISE EXCEPTION 'Não foi possível identificar o pedido no checkout.';
  END IF;

  SELECT * INTO v_order
  FROM public.vortex_kds_orders
  WHERE store_id = p_store_id AND id = v_order_id
  FOR UPDATE;

  SELECT * INTO v_sale
  FROM public.vortex_sales_history
  WHERE store_id = p_store_id AND id = v_order_id
  FOR UPDATE;

  IF v_order.id IS NULL OR v_sale.id IS NULL THEN
    RAISE EXCEPTION 'Pedido não encontrado para concluir a aplicação do benefício.';
  END IF;

  IF COALESCE((v_base_result->>'duplicate')::boolean, false) THEN
    IF v_code <> '' THEN
      IF upper(COALESCE(v_sale.coupon_code, '')) <> v_code
         OR NOT EXISTS (
           SELECT 1 FROM public.vortex_discount_redemptions
           WHERE store_id = p_store_id AND order_id = v_order_id
             AND discount_kind = 'coupon' AND discount_code = v_code
         ) THEN
        RAISE EXCEPTION 'Este pedido já foi enviado anteriormente com outro benefício. Não é possível trocar o cupom após o envio.';
      END IF;
    ELSIF v_sale.coupon_code IS NOT NULL THEN
      RAISE EXCEPTION 'Este pedido já foi enviado com cupom. Não é possível remover ou trocar o benefício após o envio.';
    ELSIF v_sale.promotion_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.vortex_discount_redemptions
      WHERE store_id = p_store_id AND order_id = v_order_id
        AND discount_kind = 'promotion' AND discount_id = v_sale.promotion_id
    ) THEN
      RAISE EXCEPTION 'O registro da promoção deste pedido não foi encontrado.';
    END IF;

    RETURN v_base_result || jsonb_build_object(
      'total', v_sale.total, 'discount', v_sale.discount,
      'coupon_code', v_sale.coupon_code, 'coupon_type', v_sale.coupon_type,
      'promotion_id', v_sale.promotion_id, 'promotion_name', v_sale.promotion_name
    );
  END IF;

  UPDATE public.vortex_sales_history
  SET customer_phone = regexp_replace(COALESCE(p_client_phone, ''), '\D', '', 'g')
  WHERE store_id = p_store_id AND id = v_order_id;

  IF v_code <> '' THEN
    v_quote := public.vortex_calculate_delivery_coupon(
      p_store_id, v_code, p_client_phone, v_sale.items, 0, 0, 0, 'digital', v_order_id
    );
    IF COALESCE((v_quote->>'coupon_applied')::boolean, false) IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'O cupom não pôde ser aplicado ao pedido digital.';
    END IF;
    v_discount_kind := 'coupon';
    v_discount_id := v_quote->>'coupon_id';
    v_discount_label := v_quote->>'coupon_code';
    v_coupon_type := v_quote->>'coupon_type';
    v_discount := COALESCE((v_quote->>'product_discount')::numeric, 0);
    v_hash := NULLIF(v_quote->>'customer_key_hash', '');
  ELSE
    v_promo := public.vortex_calculate_automatic_promotion(
      p_store_id, p_client_phone, v_sale.items, 0, 0, 'digital', v_order_id
    );
    IF COALESCE((v_promo->>'promotion_applied')::boolean, false) THEN
      v_discount_kind := 'promotion';
      v_discount_id := v_promo->>'promotion_id';
      v_discount_label := v_promo->>'promotion_name';
      v_promotion_id := v_promo->>'promotion_id';
      v_promotion_name := v_promo->>'promotion_name';
      v_coupon_type := 'promotion:' || COALESCE(v_promo->>'benefit', 'discount');
      v_discount := COALESCE((v_promo->>'product_discount')::numeric, 0);
      v_hash := NULLIF(v_promo->>'customer_key_hash', '');
    ELSE
      IF p_payment = 'Dinheiro' THEN
        IF COALESCE(p_cash_given, 0) < COALESCE(v_sale.total, 0) THEN
          RAISE EXCEPTION 'O valor informado para pagamento em dinheiro é insuficiente.';
        END IF;
        UPDATE public.vortex_sales_history
        SET paymethod = p_payment, pay_method = p_payment, updated_at = now()
        WHERE store_id = p_store_id AND id = v_order_id;
        UPDATE public.vortex_kds_orders
        SET payment = p_payment, cashgiven = COALESCE(p_cash_given, 0),
            change = greatest(0, COALESCE(p_cash_given, 0) - COALESCE(v_order.total, 0)),
            updated_at = now()
        WHERE store_id = p_store_id AND id = v_order_id;
      END IF;
      RETURN v_base_result;
    END IF;
  END IF;

  v_subtotal := COALESCE((v_quote->>'subtotal')::numeric, (v_promo->>'subtotal')::numeric, v_sale.subtotal, 0);
  v_total := greatest(0, round(v_subtotal - v_discount, 2));
  IF p_payment = 'Dinheiro' AND COALESCE(p_cash_given, 0) < v_total THEN
    RAISE EXCEPTION 'O valor informado para pagamento em dinheiro é insuficiente para o total com desconto.';
  END IF;

  UPDATE public.vortex_sales_history
  SET subtotal = v_subtotal, discount = v_discount, total = v_total,
      paymethod = p_payment, pay_method = p_payment,
      delivery_fee = 0, delivery_discount = 0,
      coupon_code = CASE WHEN v_discount_kind = 'coupon' THEN v_code ELSE NULL END,
      coupon_type = v_coupon_type,
      promotion_id = v_promotion_id, promotion_name = v_promotion_name,
      updated_at = now()
  WHERE store_id = p_store_id AND id = v_order_id;

  UPDATE public.vortex_kds_orders
  SET subtotal = v_subtotal, discount = v_discount, total = v_total,
      delivery_fee = 0, delivery_discount = 0,
      coupon_code = CASE WHEN v_discount_kind = 'coupon' THEN v_code ELSE NULL END,
      coupon_type = v_coupon_type,
      promotion_id = v_promotion_id, promotion_name = v_promotion_name,
      payment = p_payment,
      cashgiven = CASE WHEN p_payment = 'Dinheiro' THEN COALESCE(p_cash_given, 0) ELSE cashgiven END,
      change = CASE WHEN p_payment = 'Dinheiro'
        THEN greatest(0, COALESCE(p_cash_given, 0) - v_total)
        ELSE change END,
      updated_at = now()
  WHERE store_id = p_store_id AND id = v_order_id;

  INSERT INTO public.vortex_discount_redemptions (
    store_id, discount_kind, discount_id, discount_code, order_id, channel,
    customer_key_hash, product_discount, delivery_discount
  ) VALUES (
    p_store_id, v_discount_kind, v_discount_id, v_discount_label, v_order_id, 'digital',
    v_hash, v_discount, 0
  )
  ON CONFLICT (store_id, order_id, discount_kind, discount_id) DO NOTHING;

  RETURN v_base_result || jsonb_build_object(
    'total', v_total, 'subtotal', v_subtotal, 'discount', v_discount,
    'coupon_code', CASE WHEN v_discount_kind = 'coupon' THEN v_code ELSE NULL END,
    'coupon_type', v_coupon_type,
    'promotion_id', v_promotion_id, 'promotion_name', v_promotion_name
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_create_public_delivery_order(
  uuid, text, text, text, text, numeric, text, jsonb, uuid, text
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_create_public_delivery_order(
  uuid, text, text, text, text, numeric, text, jsonb, uuid, text
) TO anon, authenticated, service_role;

-- Prévia segura das promoções automáticas para o pedido manual.
-- VORTEX FOOD
-- Prévia segura de promoções automáticas no pedido manual para exibir o total
-- correto antes de confirmar pagamento em dinheiro. O checkout recalcula tudo.
-- NÃO executar até receber a confirmação de que o pacote de migrações está pronto.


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
, '\1')
        ),
        '\D', '', 'g'
      ) AS digits
    ) AS phone
    WHERE s.store_id = p_store_id
      AND CASE
        WHEN length(phone.digits) IN (12, 13) AND left(phone.digits, 2) = '55'
          THEN substr(phone.digits, 3)
        ELSE phone.digits
      END = v_phone
      AND (v_order_id IS NULL OR s.id <> v_order_id)
      AND lower(COALESCE(s.status, '')) IN ('completed', 'finished')
      AND lower(COALESCE(s.financial_status, 'paid')) <> 'reversed'
      -- Pedidos cujos itens foram todos concedidos no KDS não contam como compra.
      AND NOT EXISTS (
        SELECT 1
        FROM public.vortex_kds_orders AS k
        WHERE k.store_id = s.store_id
          AND k.id = s.id
          AND CASE
            WHEN jsonb_typeof(k.items) = 'array' THEN jsonb_array_length(k.items) > 0
            ELSE false
          END
          AND NOT EXISTS (
            SELECT 1
            FROM jsonb_array_elements(
              CASE WHEN jsonb_typeof(k.items) = 'array' THEN k.items ELSE '[]'::jsonb END
            ) AS item(value)
            WHERE COALESCE(item.value->>'billingStatus', 'charge') <> 'waive'
          )
      );

    SELECT data INTO v_customers
    FROM public.vortex_store_documents
    WHERE store_id = p_store_id AND document_key = 'customers';

    IF jsonb_typeof(v_customers) = 'array' THEN
      FOR v_customer IN SELECT value FROM jsonb_array_elements(v_customers)
      LOOP
        BEGIN
          v_customer_phone := regexp_replace(COALESCE(v_customer->>'phone', ''), '\D', '', 'g');
          IF length(v_customer_phone) IN (12, 13) AND left(v_customer_phone, 2) = '55' THEN
            v_customer_phone := substr(v_customer_phone, 3);
          END IF;
          IF v_customer_phone = v_phone
             AND NULLIF(v_customer->>'birthdate', '') IS NOT NULL THEN
            v_birthdate := (v_customer->>'birthdate')::date;
            IF extract(month FROM v_birthdate) = extract(month FROM v_now_local)
               AND extract(day FROM v_birthdate) = extract(day FROM v_now_local) THEN
              v_birthday_match := true;
              EXIT;
            END IF;
          END IF;
        EXCEPTION WHEN OTHERS THEN
          -- Um cadastro de cliente com data inválida não derruba o checkout.
          CONTINUE;
        END;
      END LOOP;
    END IF;
  END IF;

  -- Bloqueia alterações concorrentes do documento de promoções durante a avaliação.
  SELECT data INTO v_promotions
  FROM public.vortex_store_documents
  WHERE store_id = p_store_id AND document_key = 'promotions'
  FOR UPDATE;

  IF jsonb_typeof(v_promotions) IS DISTINCT FROM 'array' THEN
    RETURN jsonb_build_object(
      'success', true, 'promotion_applied', false,
      'subtotal', v_subtotal, 'product_discount', 0,
      'delivery_fee', v_delivery_fee,
      'delivery_discount', greatest(0, COALESCE(p_existing_delivery_discount, 0)),
      'total', greatest(0, round(v_subtotal + v_delivery_fee - COALESCE(p_existing_delivery_discount, 0), 2))
    );
  END IF;

  v_day := extract(dow FROM v_now_local)::integer;
  v_time := v_now_local::time;

  FOR v_promo IN SELECT value FROM jsonb_array_elements(v_promotions)
  LOOP
    -- Uma regra inválida não pode derrubar o checkout; apenas esta promoção é ignorada.
    BEGIN
    -- Documento de promoções é JSON editável: não faça cast booleano de conteúdo inválido.
    IF lower(btrim(COALESCE(v_promo->>'active', 'false'))) <> 'true' THEN
      CONTINUE;
    END IF;

    v_scope := COALESCE(NULLIF(v_promo->>'channel', ''), 'both');
    IF v_scope NOT IN ('both', p_channel, 'delivery') THEN
      CONTINUE;
    END IF;

    IF NULLIF(v_promo->>'startsAt', '') IS NOT NULL THEN
      v_start := (v_promo->>'startsAt')::timestamp;
      IF v_start AT TIME ZONE 'America/Sao_Paulo' > now() THEN CONTINUE; END IF;
    END IF;
    IF NULLIF(v_promo->>'endsAt', '') IS NOT NULL THEN
      v_end := (v_promo->>'endsAt')::timestamp;
      IF v_end AT TIME ZONE 'America/Sao_Paulo' <= now() THEN CONTINUE; END IF;
    END IF;

    v_type := COALESCE(v_promo->>'type', '');
    v_min_order := COALESCE(NULLIF(v_promo->>'minOrder', '')::numeric, 0);
    IF v_subtotal < v_min_order THEN CONTINUE; END IF;

    IF v_type = 'first_purchase' AND (length(v_phone) < 10 OR v_previous_orders <> 0) THEN
      -- Sem telefone verificável não é possível garantir que seja a primeira compra.
      CONTINUE;
    ELSIF v_type = 'birthday' AND NOT v_birthday_match THEN
      CONTINUE;
    ELSIF v_type = 'minimum_order' AND (v_min_order <= 0 OR v_subtotal < v_min_order) THEN
      CONTINUE;
    ELSIF v_type = 'loyalty' THEN
      v_order_count := greatest(1, COALESCE(NULLIF(v_promo->>'orderCount', '')::integer, 1));
      IF mod(v_previous_orders + 1, v_order_count) <> 0 THEN
        CONTINUE;
      END IF;
    ELSIF v_type = 'schedule' THEN
      v_days := btrim(COALESCE(v_promo->>'days', ''));
      -- Uma configuração de dias malformada não pode derrubar o checkout inteiro.
      IF v_days <> '' AND EXISTS (
        SELECT 1 FROM regexp_split_to_table(v_days, ',') AS configured_day(value)
        WHERE btrim(configured_day.value) !~ '^[0-6]$'
      ) THEN
        CONTINUE;
      END IF;
      IF v_days = '' AND NULLIF(v_promo->>'timeStart', '') IS NULL
         AND NULLIF(v_promo->>'timeEnd', '') IS NULL THEN
        CONTINUE;
      END IF;
      v_time_start := NULLIF(v_promo->>'timeStart', '')::time;
      v_time_end := NULLIF(v_promo->>'timeEnd', '')::time;
      v_schedule_day := v_day;
      -- Em uma faixa que atravessa a meia-noite, a madrugada pertence
      -- ao dia em que o horário começou (ex.: sexta 22h até sábado 2h).
      IF v_days <> ''
         AND v_time_start IS NOT NULL
         AND v_time_end IS NOT NULL
         AND v_time_start > v_time_end
         AND v_time <= v_time_end THEN
        v_schedule_day := (v_day + 6) % 7;
      END IF;
      IF v_days <> '' AND NOT EXISTS (
        SELECT 1 FROM regexp_split_to_table(v_days, ',') AS d(value)
        WHERE btrim(d.value) = v_schedule_day::text
      ) THEN
        CONTINUE;
      END IF;
      IF v_time_start IS NOT NULL AND v_time_end IS NOT NULL THEN
        IF v_time_start <= v_time_end THEN
          IF v_time < v_time_start OR v_time > v_time_end THEN CONTINUE; END IF;
        ELSE
          IF v_time < v_time_start AND v_time > v_time_end THEN CONTINUE; END IF;
        END IF;
      ELSIF v_time_start IS NOT NULL AND v_time < v_time_start THEN
        CONTINUE;
      ELSIF v_time_end IS NOT NULL AND v_time > v_time_end THEN
        CONTINUE;
      END IF;
    ELSIF v_type = 'combo' THEN
      IF jsonb_typeof(v_promo->'productIds') IS DISTINCT FROM 'array' THEN
        CONTINUE;
      END IF;
      IF jsonb_array_length(v_promo->'productIds') = 0 THEN
        CONTINUE;
      END IF;
      IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements_text(v_promo->'productIds') AS required_product(product_id)
        WHERE btrim(required_product.product_id) = ''
           OR NOT EXISTS (
             SELECT 1
             FROM jsonb_array_elements(p_items) AS cart_item(value)
             WHERE COALESCE(
               cart_item.value->>'productId',
               cart_item.value->>'product_id',
               cart_item.value->>'id'
             ) = btrim(required_product.product_id)
           )
      ) THEN
        CONTINUE;
      END IF;
    ELSIF v_type IN ('order_tier', 'quantity_tier') THEN
      IF jsonb_typeof(v_promo->'tiers') IS DISTINCT FROM 'array' THEN
        CONTINUE;
      END IF;
      IF v_type = 'order_tier' THEN
        v_promotion_metric := v_subtotal;
      ELSE
        SELECT COALESCE(sum(COALESCE(
          NULLIF(item.value->>'qty', '')::integer,
          NULLIF(item.value->>'quantity', '')::integer, 0
        )), 0)::numeric
        INTO v_promotion_metric
        FROM jsonb_array_elements(p_items) AS item(value);
      END IF;
      v_best_tier_threshold := 0;
      v_tier_discount_value := NULL;
      FOR v_tier IN SELECT value FROM jsonb_array_elements(v_promo->'tiers')
      LOOP
        v_tier_threshold := COALESCE(NULLIF(v_tier->>'threshold', '')::numeric, 0);
        IF v_tier_threshold > 0
           AND v_tier_threshold <= v_promotion_metric
           AND v_tier_threshold > v_best_tier_threshold THEN
          v_best_tier_threshold := v_tier_threshold;
          v_tier_discount_value := NULLIF(v_tier->>'value', '')::numeric;
        END IF;
      END LOOP;
      IF v_tier_discount_value IS NULL OR v_tier_discount_value <= 0 THEN
        CONTINUE;
      END IF;
    ELSIF v_type = 'channel' THEN
      -- O escopo já foi validado acima: manual, digital, delivery ou ambos.
      NULL;
    ELSE
      CONTINUE;
    END IF;

    v_benefit := COALESCE(v_promo->>'benefit', 'percent');
    v_value := COALESCE(NULLIF(v_promo->>'value', '')::numeric, 0);
    IF v_type IN ('order_tier', 'quantity_tier') THEN
      v_value := v_tier_discount_value;
    END IF;
    IF v_benefit IN ('percent', 'fixed', 'delivery_percent', 'delivery_fixed') AND v_value <= 0 THEN
      CONTINUE;
    END IF;
    v_product_discount := 0;
    v_delivery_discount := greatest(0, COALESCE(p_existing_delivery_discount, 0));

    IF v_benefit = 'percent' THEN
      v_product_discount := round(least(v_subtotal, v_subtotal * least(v_value, 100) / 100), 2);
    ELSIF v_benefit = 'fixed' THEN
      v_product_discount := round(least(v_subtotal, v_value), 2);
    ELSIF v_benefit = 'delivery_percent' THEN
      IF v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        CONTINUE;
      END IF;
      v_delivery_discount := round(
        COALESCE(p_existing_delivery_discount, 0)
        + (v_delivery_fee - COALESCE(p_existing_delivery_discount, 0))
          * least(v_value, 100) / 100, 2
      );
    ELSIF v_benefit = 'delivery_fixed' THEN
      IF v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        CONTINUE;
      END IF;
      v_delivery_discount := round(least(
        v_delivery_fee,
        COALESCE(p_existing_delivery_discount, 0) + v_value
      ), 2);
    ELSIF v_benefit = 'free_delivery' THEN
      -- A entrega grátis também pode ser aplicada no checkout público após a cotação segura da taxa.
      IF v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        CONTINUE;
      END IF;
      v_delivery_discount := v_delivery_fee;
    ELSE
      CONTINUE;
    END IF;

    v_candidate_saving := round(v_product_discount
      + greatest(0, v_delivery_discount - COALESCE(p_existing_delivery_discount, 0)), 2);

    IF v_candidate_saving > v_best_saving THEN
      v_best_saving := v_candidate_saving;
      v_best_id := COALESCE(NULLIF(v_promo->>'id', ''), NULLIF(v_promo->>'name', ''));
      v_best_name := COALESCE(NULLIF(v_promo->>'name', ''), 'Promoção automática');
      v_best_benefit := v_benefit;
      v_best_product_discount := v_product_discount;
      v_best_delivery_discount := v_delivery_discount;
    END IF;
    EXCEPTION WHEN others THEN
      CONTINUE;
    END;
  END LOOP;

  IF v_best_id IS NULL OR v_best_saving <= 0 THEN
    RETURN jsonb_build_object(
      'success', true, 'promotion_applied', false,
      'subtotal', v_subtotal, 'product_discount', 0,
      'delivery_fee', v_delivery_fee,
      'delivery_discount', greatest(0, COALESCE(p_existing_delivery_discount, 0)),
      'total', greatest(0, round(v_subtotal + v_delivery_fee - COALESCE(p_existing_delivery_discount, 0), 2))
    );
  END IF;

  IF p_channel = 'manual' AND v_best_saving > 0
     AND NOT public.vortex_user_has_permission(p_store_id, 'pdv.discount') THEN
    RAISE EXCEPTION 'Seu perfil não tem permissão para aplicar o desconto desta promoção.';
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'promotion_applied', true,
    'promotion_id', v_best_id,
    'promotion_name', v_best_name,
    'benefit', v_best_benefit,
    'subtotal', v_subtotal,
    'product_discount', v_best_product_discount,
    'delivery_fee', v_delivery_fee,
    'delivery_discount', v_best_delivery_discount,
    'total', greatest(0, round(v_subtotal - v_best_product_discount + v_delivery_fee - v_best_delivery_discount, 2)),
    'customer_key_hash', v_customer_hash
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.vortex_calculate_automatic_promotion(
  uuid, text, jsonb, numeric, numeric, text, text
) FROM PUBLIC, anon, authenticated;

-- Recria o pedido manual como uma única transação: venda, KDS e benefício.
CREATE OR REPLACE FUNCTION public.rpc_create_manual_delivery_order(
  p_store_id uuid,
  p_sale jsonb,
  p_order jsonb,
  p_coupon_code text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions, auth
AS $function$
DECLARE
  v_sale jsonb := p_sale;
  v_order jsonb := p_order;
  v_quote jsonb;
  v_promo jsonb;
  v_items jsonb;
  v_catalog jsonb;
  v_item jsonb;
  v_product_id text;
  v_qty integer;
  v_catalog_price numeric(12,2);
  v_client_price numeric(12,2);
  v_order_id text;
  v_phone text;
  v_subtotal numeric(12,2);
  v_items_subtotal numeric(12,2);
  v_delivery_fee numeric(12,2);
  v_existing_delivery_discount numeric(12,2);
  v_product_discount numeric(12,2) := 0;
  v_delivery_discount numeric(12,2) := 0;
  v_total numeric(12,2);
  v_discount_id text;
  v_discount_code text;
  v_discount_kind text := 'coupon';
  v_coupon_code text;
  v_coupon_type text;
  v_promotion_id text;
  v_promotion_name text;
  v_hash text;
  v_sale_result jsonb;
  v_order_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.vortex_user_has_store_access(p_store_id)
     OR NOT public.vortex_user_has_permission(p_store_id, 'delivery.manage') THEN
    RAISE EXCEPTION 'Acesso não autorizado para registrar delivery.';
  END IF;
  IF jsonb_typeof(v_sale) IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_order) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Dados da venda ou do pedido inválidos.';
  END IF;

  v_order_id := NULLIF(btrim(COALESCE(v_sale->>'id', v_order->>'id')), '');
  IF v_order_id IS NULL OR v_order_id IS DISTINCT FROM NULLIF(btrim(v_order->>'id'), '') THEN
    RAISE EXCEPTION 'Os identificadores da venda e do pedido precisam ser iguais.';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext(p_store_id::text), hashtext(v_order_id));

  v_items := COALESCE(v_sale->'items', '[]'::jsonb);
  IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' OR jsonb_array_length(v_items) = 0 THEN
    RAISE EXCEPTION 'O pedido precisa conter ao menos um item válido.';
  END IF;
  IF v_items IS DISTINCT FROM COALESCE(v_order->'items', '[]'::jsonb) THEN
    RAISE EXCEPTION 'Os itens da venda e do pedido não correspondem.';
  END IF;

  -- Preços de delivery são conferidos no catálogo da própria loja.
  -- Não basta comparar o subtotal com os preços enviados pelo navegador:
  -- isso permitiria reduzir o preço de um item e pagar menos pela venda.
  SELECT data INTO v_catalog
  FROM public.vortex_store_documents
  WHERE store_id = p_store_id AND document_key = 'catalog';

  IF jsonb_typeof(v_catalog->'products') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'O catálogo de produtos da loja não está disponível.';
  END IF;

  v_items_subtotal := 0;
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_items)
  LOOP
    v_product_id := NULLIF(btrim(COALESCE(
      v_item->>'productId', v_item->>'product_id', v_item->>'id'
    )), '');
    v_qty := COALESCE(
      NULLIF(v_item->>'qty', '')::integer,
      NULLIF(v_item->>'quantity', '')::integer, 0
    );
    v_client_price := NULLIF(v_item->>'price', '')::numeric;

    SELECT NULLIF(product.value->>'price', '')::numeric
    INTO v_catalog_price
    FROM jsonb_array_elements(v_catalog->'products') AS product(value)
    WHERE product.value->>'id' = v_product_id
      AND COALESCE((product.value->>'active')::boolean, true) IS TRUE
    LIMIT 1;

    IF v_product_id IS NULL OR v_qty < 1 OR v_qty > 100
       OR v_catalog_price IS NULL OR v_catalog_price < 0
       OR v_client_price IS NULL
       OR round(v_client_price, 2) IS DISTINCT FROM round(v_catalog_price, 2) THEN
      RAISE EXCEPTION 'Um produto, quantidade ou preço do pedido não corresponde ao catálogo atualizado. Atualize o pedido e tente novamente.';
    END IF;

    v_items_subtotal := v_items_subtotal + round(v_catalog_price * v_qty, 2);
  END LOOP;
  v_items_subtotal := round(v_items_subtotal, 2);

  v_subtotal := round(COALESCE(NULLIF(v_sale->>'subtotal', '')::numeric, 0), 2);
  IF v_subtotal <> v_items_subtotal THEN
    RAISE EXCEPTION 'O subtotal informado não corresponde aos preços atuais do catálogo.';
  END IF;

  v_phone := regexp_replace(
    COALESCE(v_sale->>'customer_phone', v_sale->>'customerPhone', v_order->>'customer_phone', v_order->>'customerPhone', ''),
    '\D', '', 'g'
  );
  v_subtotal := COALESCE(NULLIF(v_sale->>'subtotal', '')::numeric, 0);
  v_delivery_fee := COALESCE(NULLIF(v_sale->>'delivery_fee', '')::numeric, NULLIF(v_sale->>'deliveryFee', '')::numeric, 0);
  v_existing_delivery_discount := COALESCE(NULLIF(v_sale->>'base_delivery_discount', '')::numeric, NULLIF(v_sale->>'baseDeliveryDiscount', '')::numeric, 0);

  IF NULLIF(btrim(COALESCE(p_coupon_code, '')), '') IS NOT NULL THEN
    v_quote := public.vortex_calculate_delivery_coupon(
      p_store_id, p_coupon_code, v_phone, v_items, v_delivery_fee,
      0, v_existing_delivery_discount, 'manual', v_order_id
    );
    IF COALESCE((v_quote->>'coupon_applied')::boolean, false) IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'O cupom não foi aplicado.';
    END IF;
    v_discount_kind := 'coupon';
    v_discount_id := v_quote->>'coupon_id';
    v_discount_code := v_quote->>'coupon_code';
    v_coupon_code := v_quote->>'coupon_code';
    v_coupon_type := v_quote->>'coupon_type';
    v_product_discount := COALESCE((v_quote->>'product_discount')::numeric, 0);
    v_delivery_discount := COALESCE((v_quote->>'delivery_discount')::numeric, 0);
    v_hash := NULLIF(v_quote->>'customer_key_hash', '');
  ELSE
    v_promo := public.vortex_calculate_automatic_promotion(
      p_store_id, v_phone, v_items, v_delivery_fee,
      v_existing_delivery_discount, 'manual', v_order_id
    );
    IF COALESCE((v_promo->>'promotion_applied')::boolean, false) THEN
      v_discount_kind := 'promotion';
      v_discount_id := v_promo->>'promotion_id';
      v_discount_code := v_promo->>'promotion_name';
      v_promotion_id := v_promo->>'promotion_id';
      v_promotion_name := v_promo->>'promotion_name';
      v_coupon_type := 'promotion:' || COALESCE(v_promo->>'benefit', 'discount');
      v_product_discount := COALESCE((v_promo->>'product_discount')::numeric, 0);
      v_delivery_discount := COALESCE((v_promo->>'delivery_discount')::numeric, 0);
      v_hash := NULLIF(v_promo->>'customer_key_hash', '');
    ELSE
      v_product_discount := 0;
      v_delivery_discount := v_existing_delivery_discount;
    END IF;
  END IF;

  v_total := greatest(0, round(v_subtotal - v_product_discount + v_delivery_fee - v_delivery_discount, 2));
  v_sale := v_sale || jsonb_build_object(
    'subtotal', v_subtotal, 'discount', v_product_discount,
    'delivery_fee', v_delivery_fee, 'delivery_discount', v_delivery_discount,
    'courier_due', COALESCE(v_sale->'courier_due', v_sale->'courierDue'),
    'total', v_total, 'coupon_code', v_coupon_code, 'coupon_type', v_coupon_type,
    'promotion_id', v_promotion_id, 'promotion_name', v_promotion_name
  );

  IF COALESCE(v_order->>'payment', v_order->>'payMethod', '') = 'Dinheiro' THEN
    IF COALESCE(NULLIF(v_order->>'cashGiven', '')::numeric, NULLIF(v_order->>'cashgiven', '')::numeric, 0) < v_total THEN
      RAISE EXCEPTION 'O valor em dinheiro informado é insuficiente para o total atualizado.';
    END IF;
    v_order := v_order || jsonb_build_object(
      'change', round(COALESCE(NULLIF(v_order->>'cashGiven', '')::numeric, NULLIF(v_order->>'cashgiven', '')::numeric, 0) - v_total, 2)
    );
  END IF;

  v_order := v_order || jsonb_build_object(
    'subtotal', v_subtotal, 'discount', v_product_discount,
    'delivery_fee', v_delivery_fee, 'delivery_discount', v_delivery_discount,
    'courier_due', COALESCE(v_sale->'courier_due', v_sale->'courierDue', v_order->'courier_due', v_order->'courierDue'),
    'cashgiven', COALESCE(v_order->'cashgiven', v_order->'cashGiven', '0'::jsonb),
    'total', v_total, 'coupon_code', v_coupon_code, 'coupon_type', v_coupon_type,
    'promotion_id', v_promotion_id, 'promotion_name', v_promotion_name
  );

  v_sale_result := public.rpc_create_sale(p_store_id, v_sale);
  IF v_phone <> '' THEN
    UPDATE public.vortex_sales_history
    SET customer_phone = v_phone
    WHERE store_id = p_store_id AND id = v_order_id;
  END IF;
  v_order_result := public.rpc_create_kds_order(p_store_id, v_order);
  IF COALESCE((v_sale_result->>'success')::boolean, false) IS DISTINCT FROM true
     OR COALESCE((v_order_result->>'success')::boolean, false) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Não foi possível confirmar venda e pedido juntos.';
  END IF;

  IF v_promotion_id IS NOT NULL THEN
    UPDATE public.vortex_sales_history
    SET promotion_id = v_promotion_id, promotion_name = v_promotion_name
    WHERE store_id = p_store_id AND id = v_order_id;
    UPDATE public.vortex_kds_orders
    SET promotion_id = v_promotion_id, promotion_name = v_promotion_name
    WHERE store_id = p_store_id AND id = v_order_id;
  END IF;

  IF v_discount_id IS NOT NULL THEN
    INSERT INTO public.vortex_discount_redemptions (
      store_id, discount_kind, discount_id, discount_code, order_id, channel,
      customer_key_hash, product_discount, delivery_discount
    ) VALUES (
      p_store_id, v_discount_kind, v_discount_id, v_discount_code, v_order_id, 'manual',
      v_hash, v_product_discount, v_delivery_discount
    )
    ON CONFLICT (store_id, order_id, discount_kind, discount_id) DO NOTHING;
  END IF;

  RETURN jsonb_build_object(
    'success', true, 'sale', v_sale_result, 'order', v_order_result,
    'financials', jsonb_build_object(
      'subtotal', v_subtotal, 'product_discount', v_product_discount,
      'delivery_fee', v_delivery_fee, 'delivery_discount', v_delivery_discount,
      'total', v_total, 'courier_due', COALESCE(v_sale->'courier_due', v_sale->'courierDue')
    ),
    'coupon_code', v_coupon_code,
    'coupon_type', v_coupon_type,
    'promotion_id', v_promotion_id,
    'promotion_name', v_promotion_name
  );
END;
$function$;

-- O calculador é interno: somente as RPCs SECURITY DEFINER podem invocá-lo.
-- Evita execução direta por anon/authenticated e exposição do hash do telefone.
REVOKE ALL ON FUNCTION public.vortex_calculate_automatic_promotion(
  uuid, text, jsonb, numeric, numeric, text, text
) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.rpc_create_manual_delivery_order(uuid, jsonb, jsonb, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_create_manual_delivery_order(uuid, jsonb, jsonb, text)
  TO authenticated;

-- O checkout público mantém a validação anterior e escolhe: cupom informado
-- ou melhor promoção automática elegível. Nunca acumula os dois benefícios.
CREATE OR REPLACE FUNCTION public.rpc_create_public_delivery_order(
  p_store_id uuid,
  p_client_name text,
  p_client_phone text,
  p_address text,
  p_payment text,
  p_cash_given numeric,
  p_observation text,
  p_items jsonb,
  p_request_id uuid,
  p_coupon_code text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions
AS $function$
DECLARE
  v_base_result jsonb;
  v_order_id text;
  v_code text := upper(btrim(COALESCE(p_coupon_code, '')));
  v_order public.vortex_kds_orders%ROWTYPE;
  v_sale public.vortex_sales_history%ROWTYPE;
  v_quote jsonb;
  v_promo jsonb;
  v_subtotal numeric(12,2);
  v_discount numeric(12,2);
  v_total numeric(12,2);
  v_discount_id text;
  v_discount_label text;
  v_discount_kind text;
  v_coupon_type text;
  v_promotion_id text;
  v_promotion_name text;
  v_hash text;
BEGIN
  -- A autorização temporária permite que os gatilhos de segurança reconheçam
  -- esta chamada como checkout público validado. A venda é inserida antes do KDS.
  PERFORM set_config('vortex.public_delivery_checkout_validated', '1', true);

  -- O checkout legado valida o dinheiro antes de conhecer o desconto. Para
  -- pagamentos em espécie, cria-se provisoriamente como Pix e o valor real é
  -- validado e gravado abaixo, depois do cálculo do benefício na mesma transação.
  v_base_result := public.rpc_create_public_delivery_order(
    p_store_id, p_client_name, p_client_phone, p_address,
    CASE WHEN p_payment = 'Dinheiro' THEN 'Pix' ELSE p_payment END,
    CASE WHEN p_payment = 'Dinheiro' THEN 0 ELSE p_cash_given END,
    p_observation, p_items, p_request_id
  );

  v_order_id := NULLIF(v_base_result->>'order_id', '');
  IF v_order_id IS NULL THEN
    RAISE EXCEPTION 'Não foi possível identificar o pedido no checkout.';
  END IF;

  SELECT * INTO v_order
  FROM public.vortex_kds_orders
  WHERE store_id = p_store_id AND id = v_order_id
  FOR UPDATE;

  SELECT * INTO v_sale
  FROM public.vortex_sales_history
  WHERE store_id = p_store_id AND id = v_order_id
  FOR UPDATE;

  IF v_order.id IS NULL OR v_sale.id IS NULL THEN
    RAISE EXCEPTION 'Pedido não encontrado para concluir a aplicação do benefício.';
  END IF;

  IF COALESCE((v_base_result->>'duplicate')::boolean, false) THEN
    IF v_code <> '' THEN
      IF upper(COALESCE(v_sale.coupon_code, '')) <> v_code
         OR NOT EXISTS (
           SELECT 1 FROM public.vortex_discount_redemptions
           WHERE store_id = p_store_id AND order_id = v_order_id
             AND discount_kind = 'coupon' AND discount_code = v_code
         ) THEN
        RAISE EXCEPTION 'Este pedido já foi enviado anteriormente com outro benefício. Não é possível trocar o cupom após o envio.';
      END IF;
    ELSIF v_sale.coupon_code IS NOT NULL THEN
      RAISE EXCEPTION 'Este pedido já foi enviado com cupom. Não é possível remover ou trocar o benefício após o envio.';
    ELSIF v_sale.promotion_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.vortex_discount_redemptions
      WHERE store_id = p_store_id AND order_id = v_order_id
        AND discount_kind = 'promotion' AND discount_id = v_sale.promotion_id
    ) THEN
      RAISE EXCEPTION 'O registro da promoção deste pedido não foi encontrado.';
    END IF;

    RETURN v_base_result || jsonb_build_object(
      'total', v_sale.total, 'discount', v_sale.discount,
      'coupon_code', v_sale.coupon_code, 'coupon_type', v_sale.coupon_type,
      'promotion_id', v_sale.promotion_id, 'promotion_name', v_sale.promotion_name
    );
  END IF;

  UPDATE public.vortex_sales_history
  SET customer_phone = regexp_replace(COALESCE(p_client_phone, ''), '\D', '', 'g')
  WHERE store_id = p_store_id AND id = v_order_id;

  IF v_code <> '' THEN
    v_quote := public.vortex_calculate_delivery_coupon(
      p_store_id, v_code, p_client_phone, v_sale.items, 0, 0, 0, 'digital', v_order_id
    );
    IF COALESCE((v_quote->>'coupon_applied')::boolean, false) IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'O cupom não pôde ser aplicado ao pedido digital.';
    END IF;
    v_discount_kind := 'coupon';
    v_discount_id := v_quote->>'coupon_id';
    v_discount_label := v_quote->>'coupon_code';
    v_coupon_type := v_quote->>'coupon_type';
    v_discount := COALESCE((v_quote->>'product_discount')::numeric, 0);
    v_hash := NULLIF(v_quote->>'customer_key_hash', '');
  ELSE
    v_promo := public.vortex_calculate_automatic_promotion(
      p_store_id, p_client_phone, v_sale.items, 0, 0, 'digital', v_order_id
    );
    IF COALESCE((v_promo->>'promotion_applied')::boolean, false) THEN
      v_discount_kind := 'promotion';
      v_discount_id := v_promo->>'promotion_id';
      v_discount_label := v_promo->>'promotion_name';
      v_promotion_id := v_promo->>'promotion_id';
      v_promotion_name := v_promo->>'promotion_name';
      v_coupon_type := 'promotion:' || COALESCE(v_promo->>'benefit', 'discount');
      v_discount := COALESCE((v_promo->>'product_discount')::numeric, 0);
      v_hash := NULLIF(v_promo->>'customer_key_hash', '');
    ELSE
      IF p_payment = 'Dinheiro' THEN
        IF COALESCE(p_cash_given, 0) < COALESCE(v_sale.total, 0) THEN
          RAISE EXCEPTION 'O valor informado para pagamento em dinheiro é insuficiente.';
        END IF;
        UPDATE public.vortex_sales_history
        SET paymethod = p_payment, pay_method = p_payment, updated_at = now()
        WHERE store_id = p_store_id AND id = v_order_id;
        UPDATE public.vortex_kds_orders
        SET payment = p_payment, cashgiven = COALESCE(p_cash_given, 0),
            change = greatest(0, COALESCE(p_cash_given, 0) - COALESCE(v_order.total, 0)),
            updated_at = now()
        WHERE store_id = p_store_id AND id = v_order_id;
      END IF;
      RETURN v_base_result;
    END IF;
  END IF;

  v_subtotal := COALESCE((v_quote->>'subtotal')::numeric, (v_promo->>'subtotal')::numeric, v_sale.subtotal, 0);
  v_total := greatest(0, round(v_subtotal - v_discount, 2));
  IF p_payment = 'Dinheiro' AND COALESCE(p_cash_given, 0) < v_total THEN
    RAISE EXCEPTION 'O valor informado para pagamento em dinheiro é insuficiente para o total com desconto.';
  END IF;

  UPDATE public.vortex_sales_history
  SET subtotal = v_subtotal, discount = v_discount, total = v_total,
      paymethod = p_payment, pay_method = p_payment,
      delivery_fee = 0, delivery_discount = 0,
      coupon_code = CASE WHEN v_discount_kind = 'coupon' THEN v_code ELSE NULL END,
      coupon_type = v_coupon_type,
      promotion_id = v_promotion_id, promotion_name = v_promotion_name,
      updated_at = now()
  WHERE store_id = p_store_id AND id = v_order_id;

  UPDATE public.vortex_kds_orders
  SET subtotal = v_subtotal, discount = v_discount, total = v_total,
      delivery_fee = 0, delivery_discount = 0,
      coupon_code = CASE WHEN v_discount_kind = 'coupon' THEN v_code ELSE NULL END,
      coupon_type = v_coupon_type,
      promotion_id = v_promotion_id, promotion_name = v_promotion_name,
      payment = p_payment,
      cashgiven = CASE WHEN p_payment = 'Dinheiro' THEN COALESCE(p_cash_given, 0) ELSE cashgiven END,
      change = CASE WHEN p_payment = 'Dinheiro'
        THEN greatest(0, COALESCE(p_cash_given, 0) - v_total)
        ELSE change END,
      updated_at = now()
  WHERE store_id = p_store_id AND id = v_order_id;

  INSERT INTO public.vortex_discount_redemptions (
    store_id, discount_kind, discount_id, discount_code, order_id, channel,
    customer_key_hash, product_discount, delivery_discount
  ) VALUES (
    p_store_id, v_discount_kind, v_discount_id, v_discount_label, v_order_id, 'digital',
    v_hash, v_discount, 0
  )
  ON CONFLICT (store_id, order_id, discount_kind, discount_id) DO NOTHING;

  RETURN v_base_result || jsonb_build_object(
    'total', v_total, 'subtotal', v_subtotal, 'discount', v_discount,
    'coupon_code', CASE WHEN v_discount_kind = 'coupon' THEN v_code ELSE NULL END,
    'coupon_type', v_coupon_type,
    'promotion_id', v_promotion_id, 'promotion_name', v_promotion_name
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_create_public_delivery_order(
  uuid, text, text, text, text, numeric, text, jsonb, uuid, text
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_create_public_delivery_order(
  uuid, text, text, text, text, numeric, text, jsonb, uuid, text
) TO anon, authenticated, service_role;

-- Prévia segura das promoções automáticas para o pedido manual.
-- VORTEX FOOD
-- Prévia segura de promoções automáticas no pedido manual para exibir o total
-- correto antes de confirmar pagamento em dinheiro. O checkout recalcula tudo.
-- NÃO executar até receber a confirmação de que o pacote de migrações está pronto.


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
