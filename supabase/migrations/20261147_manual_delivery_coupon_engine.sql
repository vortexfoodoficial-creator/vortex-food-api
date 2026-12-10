-- VORTEX FOOD
-- Motor central de cupons: validação e prévia no banco, compartilhadas pelos checkouts.
-- A gravação final de pedidos manual e digital fica na migração do motor de promoções.
-- NÃO executar até receber a confirmação de que o pacote de migrações está pronto.

BEGIN;

CREATE OR REPLACE FUNCTION public.vortex_calculate_delivery_coupon(
  p_store_id uuid,
  p_coupon_code text,
  p_customer_phone text,
  p_items jsonb,
  p_delivery_fee numeric,
  p_existing_product_discount numeric DEFAULT 0,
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
  v_doc jsonb;
  v_coupon jsonb;
  v_code text := upper(btrim(COALESCE(p_coupon_code, '')));
  v_customer_hash text;
  v_phone text;
  v_total_uses bigint;
  v_customer_uses bigint;
  v_subtotal numeric(12,2) := 0;
  v_product_discount numeric(12,2) := 0;
  v_delivery_discount numeric(12,2) := 0;
  v_delivery_fee numeric(12,2) := greatest(0, COALESCE(p_delivery_fee, 0));
  v_min_order numeric(12,2) := 0;
  v_value numeric(12,2) := 0;
  v_product_id text;
  v_free_product_id text;
  v_buy_qty integer := 1;
  v_get_qty integer := 1;
  v_get_discount numeric(6,2) := 100;
  v_buy_count integer := 0;
  v_benefit_count integer := 0;
  v_qty integer;
  v_price numeric(12,2);
  v_item jsonb;
  v_item_id text;
  v_source_items jsonb := COALESCE(p_items, '[]'::jsonb);
  v_items jsonb;
  v_catalog jsonb;
  v_category_name text;
  v_discount_type text;
  v_order_id text := NULLIF(btrim(COALESCE(p_order_id, '')), '');
BEGIN
  IF p_store_id IS NULL OR jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Dados do pedido inválidos.';
  END IF;
  IF p_channel NOT IN ('manual', 'digital') THEN
    RAISE EXCEPTION 'Canal de pedido inválido para aplicação de cupom.';
  END IF;
  IF p_channel = 'manual' THEN
    IF NOT public.vortex_user_has_store_access(p_store_id)
       OR NOT public.vortex_user_has_permission(p_store_id, 'delivery.manage') THEN
      RAISE EXCEPTION 'Acesso não autorizado para aplicar cupom neste pedido.';
    END IF;
  ELSIF NOT public.rpc_get_public_delivery_enabled(p_store_id) THEN
    RAISE EXCEPTION 'O cardápio público deste estabelecimento não está habilitado.';
  END IF;

  -- Categorias são resolvidas no catálogo da própria loja, nunca confiando
  -- em categoria enviada pelo navegador.
  SELECT data INTO v_catalog
  FROM public.vortex_store_documents
  WHERE store_id = p_store_id AND document_key = 'catalog';

  SELECT COALESCE(jsonb_agg(
    item.value || jsonb_build_object(
      'category', COALESCE(product.value->>'group', ''),
      'catalogPrice', COALESCE(NULLIF(product.value->>'price', '')::numeric, 0)
    )
  ), '[]'::jsonb)
  INTO v_items
  FROM jsonb_array_elements(v_source_items) AS item(value)
  LEFT JOIN LATERAL (
    SELECT p.value
    FROM jsonb_array_elements(
      CASE WHEN jsonb_typeof(v_catalog->'products') = 'array'
        THEN v_catalog->'products' ELSE '[]'::jsonb END
    ) AS p(value)
    WHERE p.value->>'id' = COALESCE(item.value->>'productId', item.value->>'product_id', item.value->>'id')
    LIMIT 1
  ) AS product ON true;

  FOR v_item IN SELECT value FROM jsonb_array_elements(v_items)
  LOOP
    v_item_id := COALESCE(v_item->>'productId', v_item->>'product_id', v_item->>'id');
    v_qty := COALESCE(NULLIF(v_item->>'qty', '')::integer,
                      NULLIF(v_item->>'quantity', '')::integer, 0);
    v_price := COALESCE(NULLIF(v_item->>'price', '')::numeric, 0);
    IF (v_code <> '' AND v_item_id IS NULL) OR v_qty < 1 OR v_qty > 100 OR v_price < 0 THEN
      RAISE EXCEPTION 'Há um item inválido no pedido.';
    END IF;
    v_subtotal := v_subtotal + round(v_price * v_qty, 2);
  END LOOP;
  v_subtotal := round(v_subtotal, 2);

  IF v_code = '' THEN
    RETURN jsonb_build_object(
      'success', true, 'coupon_applied', false, 'subtotal', v_subtotal,
      'product_discount', 0, 'delivery_discount', 0,
      'delivery_fee', v_delivery_fee, 'total', round(v_subtotal + v_delivery_fee, 2)
    );
  END IF;

  -- O bloqueio da linha do catálogo serializa validações/resgates da mesma loja.
  SELECT data INTO v_doc
  FROM public.vortex_store_documents
  WHERE store_id = p_store_id AND document_key = 'coupons'
  FOR UPDATE;

  IF v_doc IS NULL OR jsonb_typeof(v_doc) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Catálogo de cupons não encontrado para este estabelecimento.';
  END IF;

  SELECT c.value INTO v_coupon
  FROM jsonb_array_elements(v_doc) AS c(value)
  WHERE upper(btrim(COALESCE(c.value->>'code', ''))) = v_code
  LIMIT 1;

  IF v_coupon IS NULL THEN
    RAISE EXCEPTION 'Cupom não encontrado.';
  END IF;
  IF COALESCE(v_coupon->>'status', 'inactive') <> 'active' THEN
    RAISE EXCEPTION 'Este cupom não está ativo.';
  END IF;

  IF NULLIF(v_coupon->>'startsAt', '') IS NOT NULL
     AND (v_coupon->>'startsAt')::timestamp AT TIME ZONE 'America/Sao_Paulo' > now() THEN
    RAISE EXCEPTION 'Este cupom ainda não começou.';
  END IF;
  IF NULLIF(v_coupon->>'expiration', '') IS NOT NULL
     AND (v_coupon->>'expiration')::timestamp AT TIME ZONE 'America/Sao_Paulo' <= now() THEN
    RAISE EXCEPTION 'Este cupom expirou.';
  END IF;

  -- Dias da semana seguem o horário local de São Paulo (0 = domingo).
  -- Cupons antigos sem a propriedade "days" continuam válidos todos os dias.
  IF NULLIF(btrim(COALESCE(v_coupon->>'days', '')), '') IS NOT NULL THEN
    IF EXISTS (
      SELECT 1
      FROM regexp_split_to_table(v_coupon->>'days', ',') AS d(value)
      WHERE btrim(d.value) !~ '^[0-6]
  IF v_coupon ? 'channels'
     AND jsonb_typeof(v_coupon->'channels') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'A configuração de canais deste cupom é inválida. Edite e salve o cupom novamente.';
  END IF;

  IF NOT COALESCE(
    (SELECT bool_or(value = p_channel)
     FROM jsonb_array_elements_text(
       CASE WHEN jsonb_typeof(v_coupon->'channels') = 'array'
         THEN v_coupon->'channels' ELSE '["manual","digital"]'::jsonb END
     ) AS channel(value)),
    jsonb_typeof(v_coupon->'channels') IS DISTINCT FROM 'array'
  ) THEN
    RAISE EXCEPTION 'Este cupom não é válido para pedidos %.', CASE WHEN p_channel = 'digital' THEN 'digitais' ELSE 'manuais' END;
  END IF;

  v_min_order := COALESCE(NULLIF(v_coupon->>'minOrder', '')::numeric, 0);
  IF v_min_order < 0
     OR COALESCE(NULLIF(v_coupon->>'maxUses', '')::integer, 0) < 0
     OR COALESCE(NULLIF(v_coupon->>'perCustomerLimit', '')::integer, 0) < 0 THEN
    RAISE EXCEPTION 'As regras de limite deste cupom são inválidas.';
  END IF;
  IF v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'O pedido não atingiu o valor mínimo para este cupom.';
  END IF;

  IF COALESCE((v_coupon->>'stackable')::boolean, false) = false
     AND (COALESCE(p_existing_product_discount, 0) > 0
       OR COALESCE(p_existing_delivery_discount, 0) > 0) THEN
    RAISE EXCEPTION 'Este cupom não pode ser combinado com outro desconto.';
  END IF;

  IF p_channel = 'manual' AND NOT public.vortex_user_has_permission(p_store_id, 'pdv.discount') THEN
    RAISE EXCEPTION 'Seu perfil não tem permissão para aplicar descontos neste pedido.';
  END IF;

  v_phone := regexp_replace(COALESCE(p_customer_phone, ''), '\D', '', 'g');
  IF length(v_phone) IN (12, 13) AND left(v_phone, 2) = '55' THEN
    v_phone := substr(v_phone, 3);
  END IF;
  v_customer_hash := CASE
    WHEN length(v_phone) >= 10 THEN encode(digest(v_phone, 'sha256'), 'hex')
    ELSE NULL
  END;
  IF COALESCE(NULLIF(v_coupon->>'maxUses', '')::integer, 0) > 0 THEN
    SELECT count(*) INTO v_total_uses
    FROM public.vortex_discount_redemptions
    WHERE store_id = p_store_id
      AND discount_kind = 'coupon'
      AND discount_id = COALESCE(v_coupon->>'id', v_code)
      AND reversed_at IS NULL
      AND (v_order_id IS NULL OR order_id <> v_order_id);

    IF v_total_uses >= (v_coupon->>'maxUses')::integer THEN
      RAISE EXCEPTION 'Este cupom atingiu o limite total de utilizações.';
    END IF;
  END IF;

  IF COALESCE(NULLIF(v_coupon->>'perCustomerLimit', '')::integer, 0) > 0 THEN
    IF v_customer_hash IS NULL THEN
      RAISE EXCEPTION 'Informe um telefone válido para verificar o limite deste cupom.';
    END IF;
    SELECT count(*) INTO v_customer_uses
    FROM public.vortex_discount_redemptions
    WHERE store_id = p_store_id
      AND discount_kind = 'coupon'
      AND discount_id = COALESCE(v_coupon->>'id', v_code)
      AND customer_key_hash = v_customer_hash
      AND reversed_at IS NULL
      AND (v_order_id IS NULL OR order_id <> v_order_id);

    IF v_customer_uses >= (v_coupon->>'perCustomerLimit')::integer THEN
      RAISE EXCEPTION 'Este cliente já atingiu o limite de uso deste cupom.';
    END IF;
  END IF;

  v_discount_type := COALESCE(v_coupon->>'type', '');
  v_value := COALESCE(NULLIF(v_coupon->>'value', '')::numeric, 0);
  IF v_discount_type IN ('percent', 'fixed', 'product_discount', 'category_discount', 'delivery_percent', 'delivery_fixed') AND v_value <= 0 THEN
    RAISE EXCEPTION 'O valor deste cupom é inválido.';
  END IF;
  v_product_id := COALESCE(v_coupon->>'productId', '');
  v_free_product_id := COALESCE(v_coupon->>'freeProductId', '');
  v_category_name := NULLIF(btrim(COALESCE(v_coupon->>'categoryName', '')), '');
  v_buy_qty := greatest(1, COALESCE(NULLIF(v_coupon->>'buyQty', '')::integer, 1));
  v_get_qty := greatest(1, COALESCE(NULLIF(v_coupon->>'getQty', '')::integer, 1));
  v_get_discount := least(100, greatest(1, COALESCE(NULLIF(v_coupon->>'getDiscount', '')::numeric, 100)));

  CASE v_discount_type
    WHEN 'percent' THEN
      v_product_discount := round(least(v_subtotal, v_subtotal * least(v_value, 100) / 100), 2);
    WHEN 'fixed' THEN
      v_product_discount := round(least(v_subtotal, v_value), 2);
    WHEN 'delivery_percent' THEN
      IF p_channel = 'digital' OR v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        RAISE EXCEPTION 'Este desconto na entrega só pode ser usado quando existe taxa de delivery calculada.';
      END IF;
      v_delivery_discount := round(
        (v_delivery_fee - COALESCE(p_existing_delivery_discount, 0))
        * least(v_value, 100) / 100, 2
      );
    WHEN 'delivery_fixed' THEN
      IF p_channel = 'digital' OR v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        RAISE EXCEPTION 'Este desconto na entrega só pode ser usado quando existe taxa de delivery calculada.';
      END IF;
      v_delivery_discount := round(least(
        v_delivery_fee - COALESCE(p_existing_delivery_discount, 0), v_value
      ), 2);
    WHEN 'free_delivery' THEN
      IF p_channel = 'digital' AND v_delivery_fee <= 0 THEN
        RAISE EXCEPTION 'A taxa de entrega do cardápio digital ainda não está configurada para permitir este benefício.';
      END IF;
      IF v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        RAISE EXCEPTION 'A entrega já está gratuita pelas regras atuais; este cupom não geraria desconto adicional.';
      END IF;
      v_delivery_discount := round(greatest(0, v_delivery_fee - COALESCE(p_existing_delivery_discount, 0)), 2);
    WHEN 'category_discount' THEN
      IF v_category_name IS NULL THEN
        RAISE EXCEPTION 'Configure a categoria participante neste cupom.';
      END IF;
      SELECT round(COALESCE(sum(
        LEAST(
          COALESCE(NULLIF(i.value->>'catalogPrice', '')::numeric, 0),
          COALESCE(NULLIF(i.value->>'price', '')::numeric, 0)
        )
        * COALESCE(NULLIF(i.value->>'qty', '')::integer,
                   NULLIF(i.value->>'quantity', '')::integer, 0)
        * least(v_value, 100) / 100
      ), 0), 2)
      INTO v_product_discount
      FROM jsonb_array_elements(v_items) AS i(value)
      WHERE lower(btrim(COALESCE(i.value->>'category', ''))) = lower(v_category_name);
      IF v_product_discount <= 0 THEN
        RAISE EXCEPTION 'Adicione ao pedido pelo menos um produto da categoria participante.';
      END IF;
    WHEN 'product_discount' THEN
      SELECT COALESCE(sum(round(
        COALESCE(NULLIF(i.value->>'price', '')::numeric, 0)
        * COALESCE(NULLIF(i.value->>'qty', '')::integer,
                   NULLIF(i.value->>'quantity', '')::integer, 0)
        * least(v_value, 100) / 100, 2
      )), 0)
      INTO v_product_discount
      FROM jsonb_array_elements(v_items) AS i(value)
      WHERE COALESCE(i.value->>'productId', i.value->>'product_id', i.value->>'id') = v_product_id;
      IF v_product_discount <= 0 THEN
        RAISE EXCEPTION 'Adicione o produto participante ao pedido para usar este cupom.';
      END IF;
    WHEN 'free_product' THEN
      -- Concede somente a quantidade Y configurada; unidades excedentes
      -- do mesmo produto continuam sendo cobradas normalmente.
      SELECT round(COALESCE(sum(
        eligible.price * greatest(0, least(eligible.qty, v_get_qty - eligible.qty_before))
      ), 0), 2)
      INTO v_product_discount
      FROM (
        SELECT
          COALESCE(NULLIF(i.value->>'price', '')::numeric, 0) AS price,
          COALESCE(NULLIF(i.value->>'qty', '')::integer,
                   NULLIF(i.value->>'quantity', '')::integer, 0) AS qty,
          COALESCE(sum(COALESCE(NULLIF(i.value->>'qty', '')::integer,
                                NULLIF(i.value->>'quantity', '')::integer, 0))
            OVER (ORDER BY i.ordinality ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS qty_before
        FROM jsonb_array_elements(v_items) WITH ORDINALITY AS i(value, ordinality)
        WHERE COALESCE(i.value->>'productId', i.value->>'product_id', i.value->>'id') = v_free_product_id
      ) AS eligible;
      IF v_product_discount <= 0 THEN
        RAISE EXCEPTION 'Adicione o produto grátis ao pedido para usar este cupom.';
      END IF;
    WHEN 'bogo' THEN
      SELECT COALESCE(sum(COALESCE(NULLIF(i.value->>'qty', '')::integer,
                                   NULLIF(i.value->>'quantity', '')::integer, 0)), 0)
      INTO v_buy_count
      FROM jsonb_array_elements(v_items) AS i(value)
      WHERE COALESCE(i.value->>'productId', i.value->>'product_id', i.value->>'id') = v_product_id;

      SELECT COALESCE(sum(COALESCE(NULLIF(i.value->>'qty', '')::integer,
                                   NULLIF(i.value->>'quantity', '')::integer, 0)), 0)
      INTO v_benefit_count
      FROM jsonb_array_elements(v_items) AS i(value)
      WHERE COALESCE(i.value->>'productId', i.value->>'product_id', i.value->>'id') = v_free_product_id;

      IF v_product_id = v_free_product_id THEN
        -- Quando X e Y são o mesmo produto, as unidades de compra também
        -- aparecem na contagem do benefício. Cada combo precisa reservar
        -- primeiro X unidades pagas e só então conceder Y unidades.
        v_get_qty := floor(
          v_buy_count::numeric / (v_buy_qty::numeric + v_get_qty::numeric)
        )::integer * v_get_qty;
      ELSE
        v_get_qty := least(v_benefit_count, floor(v_buy_count::numeric / v_buy_qty)::integer * v_get_qty);
      END IF;
      IF v_get_qty <= 0 THEN
        RAISE EXCEPTION 'A quantidade de produtos no carrinho não atende à regra compre X e leve Y.';
      END IF;

      -- Limita o benefício à quantidade elegível mesmo quando o mesmo
      -- produto aparece dividido em várias linhas do carrinho.
      SELECT round(COALESCE(sum(
        eligible.price * greatest(0, least(eligible.qty, v_get_qty - eligible.qty_before))
        * v_get_discount / 100
      ), 0), 2)
      INTO v_product_discount
      FROM (
        SELECT
          COALESCE(NULLIF(i.value->>'price', '')::numeric, 0) AS price,
          COALESCE(NULLIF(i.value->>'qty', '')::integer,
                   NULLIF(i.value->>'quantity', '')::integer, 0) AS qty,
          COALESCE(sum(COALESCE(NULLIF(i.value->>'qty', '')::integer,
                                NULLIF(i.value->>'quantity', '')::integer, 0))
            OVER (ORDER BY i.ordinality ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS qty_before
        FROM jsonb_array_elements(v_items) WITH ORDINALITY AS i(value, ordinality)
        WHERE COALESCE(i.value->>'productId', i.value->>'product_id', i.value->>'id') = v_free_product_id
      ) AS eligible;
    ELSE
      RAISE EXCEPTION 'Tipo de cupom ainda não suportado para pedidos %.', CASE WHEN p_channel = 'digital' THEN 'digitais' ELSE 'manuais' END;
  END CASE;

  v_product_discount := least(v_subtotal, greatest(0, round(COALESCE(p_existing_product_discount, 0) + v_product_discount, 2)));
  v_delivery_discount := least(v_delivery_fee, greatest(0, round(COALESCE(p_existing_delivery_discount, 0) + v_delivery_discount, 2)));

  RETURN jsonb_build_object(
    'success', true,
    'coupon_applied', true,
    'coupon_id', COALESCE(v_coupon->>'id', v_code),
    'coupon_code', v_code,
    'coupon_type', v_discount_type,
    'subtotal', v_subtotal,
    'product_discount', v_product_discount,
    'delivery_fee', v_delivery_fee,
    'delivery_discount', v_delivery_discount,
    'total', greatest(0, round(v_subtotal - v_product_discount + v_delivery_fee - v_delivery_discount, 2)),
    'customer_key_hash', v_customer_hash
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.vortex_calculate_delivery_coupon(
  uuid, text, text, jsonb, numeric, numeric, numeric, text, text
) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.rpc_quote_manual_delivery_coupon(
  p_store_id uuid,
  p_coupon_code text,
  p_customer_phone text,
  p_items jsonb,
  p_delivery_fee numeric,
  p_existing_product_discount numeric DEFAULT 0,
  p_existing_delivery_discount numeric DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions
AS $function$
BEGIN
  RETURN public.vortex_calculate_delivery_coupon(
    p_store_id, p_coupon_code, p_customer_phone, p_items, p_delivery_fee,
    p_existing_product_discount, p_existing_delivery_discount, 'manual', NULL
  ) - 'customer_key_hash';
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_quote_manual_delivery_coupon(
  uuid, text, text, jsonb, numeric, numeric, numeric
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_quote_manual_delivery_coupon(
  uuid, text, text, jsonb, numeric, numeric, numeric
) TO authenticated;



COMMIT;

    ) THEN
      RAISE EXCEPTION 'A configuração de dias deste cupom é inválida.';
    END IF;
    IF NOT EXISTS (
      SELECT 1
      FROM regexp_split_to_table(v_coupon->>'days', ',') AS d(value)
      WHERE btrim(d.value) = extract(dow FROM (now() AT TIME ZONE 'America/Sao_Paulo'))::integer::text
    ) THEN
      RAISE EXCEPTION 'Este cupom não é válido para hoje.';
    END IF;
  END IF;

  IF v_coupon ? 'channels'
     AND jsonb_typeof(v_coupon->'channels') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'A configuração de canais deste cupom é inválida. Edite e salve o cupom novamente.';
  END IF;

  IF NOT COALESCE(
    (SELECT bool_or(value = p_channel)
     FROM jsonb_array_elements_text(
       CASE WHEN jsonb_typeof(v_coupon->'channels') = 'array'
         THEN v_coupon->'channels' ELSE '["manual","digital"]'::jsonb END
     ) AS channel(value)),
    jsonb_typeof(v_coupon->'channels') IS DISTINCT FROM 'array'
  ) THEN
    RAISE EXCEPTION 'Este cupom não é válido para pedidos %.', CASE WHEN p_channel = 'digital' THEN 'digitais' ELSE 'manuais' END;
  END IF;

  v_min_order := COALESCE(NULLIF(v_coupon->>'minOrder', '')::numeric, 0);
  IF v_min_order < 0
     OR COALESCE(NULLIF(v_coupon->>'maxUses', '')::integer, 0) < 0
     OR COALESCE(NULLIF(v_coupon->>'perCustomerLimit', '')::integer, 0) < 0 THEN
    RAISE EXCEPTION 'As regras de limite deste cupom são inválidas.';
  END IF;
  IF v_subtotal < v_min_order THEN
    RAISE EXCEPTION 'O pedido não atingiu o valor mínimo para este cupom.';
  END IF;

  IF COALESCE((v_coupon->>'stackable')::boolean, false) = false
     AND (COALESCE(p_existing_product_discount, 0) > 0
       OR COALESCE(p_existing_delivery_discount, 0) > 0) THEN
    RAISE EXCEPTION 'Este cupom não pode ser combinado com outro desconto.';
  END IF;

  IF p_channel = 'manual' AND NOT public.vortex_user_has_permission(p_store_id, 'pdv.discount') THEN
    RAISE EXCEPTION 'Seu perfil não tem permissão para aplicar descontos neste pedido.';
  END IF;

  v_phone := regexp_replace(COALESCE(p_customer_phone, ''), '\D', '', 'g');
  IF length(v_phone) IN (12, 13) AND left(v_phone, 2) = '55' THEN
    v_phone := substr(v_phone, 3);
  END IF;
  v_customer_hash := CASE
    WHEN length(v_phone) >= 10 THEN encode(digest(v_phone, 'sha256'), 'hex')
    ELSE NULL
  END;
  IF COALESCE(NULLIF(v_coupon->>'maxUses', '')::integer, 0) > 0 THEN
    SELECT count(*) INTO v_total_uses
    FROM public.vortex_discount_redemptions
    WHERE store_id = p_store_id
      AND discount_kind = 'coupon'
      AND discount_id = COALESCE(v_coupon->>'id', v_code)
      AND reversed_at IS NULL
      AND (v_order_id IS NULL OR order_id <> v_order_id);

    IF v_total_uses >= (v_coupon->>'maxUses')::integer THEN
      RAISE EXCEPTION 'Este cupom atingiu o limite total de utilizações.';
    END IF;
  END IF;

  IF COALESCE(NULLIF(v_coupon->>'perCustomerLimit', '')::integer, 0) > 0 THEN
    IF v_customer_hash IS NULL THEN
      RAISE EXCEPTION 'Informe um telefone válido para verificar o limite deste cupom.';
    END IF;
    SELECT count(*) INTO v_customer_uses
    FROM public.vortex_discount_redemptions
    WHERE store_id = p_store_id
      AND discount_kind = 'coupon'
      AND discount_id = COALESCE(v_coupon->>'id', v_code)
      AND customer_key_hash = v_customer_hash
      AND reversed_at IS NULL
      AND (v_order_id IS NULL OR order_id <> v_order_id);

    IF v_customer_uses >= (v_coupon->>'perCustomerLimit')::integer THEN
      RAISE EXCEPTION 'Este cliente já atingiu o limite de uso deste cupom.';
    END IF;
  END IF;

  v_discount_type := COALESCE(v_coupon->>'type', '');
  v_value := COALESCE(NULLIF(v_coupon->>'value', '')::numeric, 0);
  IF v_discount_type IN ('percent', 'fixed', 'product_discount', 'category_discount', 'delivery_percent', 'delivery_fixed') AND v_value <= 0 THEN
    RAISE EXCEPTION 'O valor deste cupom é inválido.';
  END IF;
  v_product_id := COALESCE(v_coupon->>'productId', '');
  v_free_product_id := COALESCE(v_coupon->>'freeProductId', '');
  v_category_name := NULLIF(btrim(COALESCE(v_coupon->>'categoryName', '')), '');
  v_buy_qty := greatest(1, COALESCE(NULLIF(v_coupon->>'buyQty', '')::integer, 1));
  v_get_qty := greatest(1, COALESCE(NULLIF(v_coupon->>'getQty', '')::integer, 1));
  v_get_discount := least(100, greatest(1, COALESCE(NULLIF(v_coupon->>'getDiscount', '')::numeric, 100)));

  CASE v_discount_type
    WHEN 'percent' THEN
      v_product_discount := round(least(v_subtotal, v_subtotal * least(v_value, 100) / 100), 2);
    WHEN 'fixed' THEN
      v_product_discount := round(least(v_subtotal, v_value), 2);
    WHEN 'delivery_percent' THEN
      IF p_channel = 'digital' OR v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        RAISE EXCEPTION 'Este desconto na entrega só pode ser usado quando existe taxa de delivery calculada.';
      END IF;
      v_delivery_discount := round(
        (v_delivery_fee - COALESCE(p_existing_delivery_discount, 0))
        * least(v_value, 100) / 100, 2
      );
    WHEN 'delivery_fixed' THEN
      IF p_channel = 'digital' OR v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        RAISE EXCEPTION 'Este desconto na entrega só pode ser usado quando existe taxa de delivery calculada.';
      END IF;
      v_delivery_discount := round(least(
        v_delivery_fee - COALESCE(p_existing_delivery_discount, 0), v_value
      ), 2);
    WHEN 'free_delivery' THEN
      IF p_channel = 'digital' AND v_delivery_fee <= 0 THEN
        RAISE EXCEPTION 'A taxa de entrega do cardápio digital ainda não está configurada para permitir este benefício.';
      END IF;
      IF v_delivery_fee <= COALESCE(p_existing_delivery_discount, 0) THEN
        RAISE EXCEPTION 'A entrega já está gratuita pelas regras atuais; este cupom não geraria desconto adicional.';
      END IF;
      v_delivery_discount := round(greatest(0, v_delivery_fee - COALESCE(p_existing_delivery_discount, 0)), 2);
    WHEN 'category_discount' THEN
      IF v_category_name IS NULL THEN
        RAISE EXCEPTION 'Configure a categoria participante neste cupom.';
      END IF;
      SELECT round(COALESCE(sum(
        LEAST(
          COALESCE(NULLIF(i.value->>'catalogPrice', '')::numeric, 0),
          COALESCE(NULLIF(i.value->>'price', '')::numeric, 0)
        )
        * COALESCE(NULLIF(i.value->>'qty', '')::integer,
                   NULLIF(i.value->>'quantity', '')::integer, 0)
        * least(v_value, 100) / 100
      ), 0), 2)
      INTO v_product_discount
      FROM jsonb_array_elements(v_items) AS i(value)
      WHERE lower(btrim(COALESCE(i.value->>'category', ''))) = lower(v_category_name);
      IF v_product_discount <= 0 THEN
        RAISE EXCEPTION 'Adicione ao pedido pelo menos um produto da categoria participante.';
      END IF;
    WHEN 'product_discount' THEN
      SELECT COALESCE(sum(round(
        COALESCE(NULLIF(i.value->>'price', '')::numeric, 0)
        * COALESCE(NULLIF(i.value->>'qty', '')::integer,
                   NULLIF(i.value->>'quantity', '')::integer, 0)
        * least(v_value, 100) / 100, 2
      )), 0)
      INTO v_product_discount
      FROM jsonb_array_elements(v_items) AS i(value)
      WHERE COALESCE(i.value->>'productId', i.value->>'product_id', i.value->>'id') = v_product_id;
      IF v_product_discount <= 0 THEN
        RAISE EXCEPTION 'Adicione o produto participante ao pedido para usar este cupom.';
      END IF;
    WHEN 'free_product' THEN
      -- Concede somente a quantidade Y configurada; unidades excedentes
      -- do mesmo produto continuam sendo cobradas normalmente.
      SELECT round(COALESCE(sum(
        eligible.price * greatest(0, least(eligible.qty, v_get_qty - eligible.qty_before))
      ), 0), 2)
      INTO v_product_discount
      FROM (
        SELECT
          COALESCE(NULLIF(i.value->>'price', '')::numeric, 0) AS price,
          COALESCE(NULLIF(i.value->>'qty', '')::integer,
                   NULLIF(i.value->>'quantity', '')::integer, 0) AS qty,
          COALESCE(sum(COALESCE(NULLIF(i.value->>'qty', '')::integer,
                                NULLIF(i.value->>'quantity', '')::integer, 0))
            OVER (ORDER BY i.ordinality ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS qty_before
        FROM jsonb_array_elements(v_items) WITH ORDINALITY AS i(value, ordinality)
        WHERE COALESCE(i.value->>'productId', i.value->>'product_id', i.value->>'id') = v_free_product_id
      ) AS eligible;
      IF v_product_discount <= 0 THEN
        RAISE EXCEPTION 'Adicione o produto grátis ao pedido para usar este cupom.';
      END IF;
    WHEN 'bogo' THEN
      SELECT COALESCE(sum(COALESCE(NULLIF(i.value->>'qty', '')::integer,
                                   NULLIF(i.value->>'quantity', '')::integer, 0)), 0)
      INTO v_buy_count
      FROM jsonb_array_elements(v_items) AS i(value)
      WHERE COALESCE(i.value->>'productId', i.value->>'product_id', i.value->>'id') = v_product_id;

      SELECT COALESCE(sum(COALESCE(NULLIF(i.value->>'qty', '')::integer,
                                   NULLIF(i.value->>'quantity', '')::integer, 0)), 0)
      INTO v_benefit_count
      FROM jsonb_array_elements(v_items) AS i(value)
      WHERE COALESCE(i.value->>'productId', i.value->>'product_id', i.value->>'id') = v_free_product_id;

      IF v_product_id = v_free_product_id THEN
        -- Quando X e Y são o mesmo produto, as unidades de compra também
        -- aparecem na contagem do benefício. Cada combo precisa reservar
        -- primeiro X unidades pagas e só então conceder Y unidades.
        v_get_qty := floor(
          v_buy_count::numeric / (v_buy_qty::numeric + v_get_qty::numeric)
        )::integer * v_get_qty;
      ELSE
        v_get_qty := least(v_benefit_count, floor(v_buy_count::numeric / v_buy_qty)::integer * v_get_qty);
      END IF;
      IF v_get_qty <= 0 THEN
        RAISE EXCEPTION 'A quantidade de produtos no carrinho não atende à regra compre X e leve Y.';
      END IF;

      -- Limita o benefício à quantidade elegível mesmo quando o mesmo
      -- produto aparece dividido em várias linhas do carrinho.
      SELECT round(COALESCE(sum(
        eligible.price * greatest(0, least(eligible.qty, v_get_qty - eligible.qty_before))
        * v_get_discount / 100
      ), 0), 2)
      INTO v_product_discount
      FROM (
        SELECT
          COALESCE(NULLIF(i.value->>'price', '')::numeric, 0) AS price,
          COALESCE(NULLIF(i.value->>'qty', '')::integer,
                   NULLIF(i.value->>'quantity', '')::integer, 0) AS qty,
          COALESCE(sum(COALESCE(NULLIF(i.value->>'qty', '')::integer,
                                NULLIF(i.value->>'quantity', '')::integer, 0))
            OVER (ORDER BY i.ordinality ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS qty_before
        FROM jsonb_array_elements(v_items) WITH ORDINALITY AS i(value, ordinality)
        WHERE COALESCE(i.value->>'productId', i.value->>'product_id', i.value->>'id') = v_free_product_id
      ) AS eligible;
    ELSE
      RAISE EXCEPTION 'Tipo de cupom ainda não suportado para pedidos %.', CASE WHEN p_channel = 'digital' THEN 'digitais' ELSE 'manuais' END;
  END CASE;

  v_product_discount := least(v_subtotal, greatest(0, round(COALESCE(p_existing_product_discount, 0) + v_product_discount, 2)));
  v_delivery_discount := least(v_delivery_fee, greatest(0, round(COALESCE(p_existing_delivery_discount, 0) + v_delivery_discount, 2)));

  RETURN jsonb_build_object(
    'success', true,
    'coupon_applied', true,
    'coupon_id', COALESCE(v_coupon->>'id', v_code),
    'coupon_code', v_code,
    'coupon_type', v_discount_type,
    'subtotal', v_subtotal,
    'product_discount', v_product_discount,
    'delivery_fee', v_delivery_fee,
    'delivery_discount', v_delivery_discount,
    'total', greatest(0, round(v_subtotal - v_product_discount + v_delivery_fee - v_delivery_discount, 2)),
    'customer_key_hash', v_customer_hash
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.vortex_calculate_delivery_coupon(
  uuid, text, text, jsonb, numeric, numeric, numeric, text, text
) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.rpc_quote_manual_delivery_coupon(
  p_store_id uuid,
  p_coupon_code text,
  p_customer_phone text,
  p_items jsonb,
  p_delivery_fee numeric,
  p_existing_product_discount numeric DEFAULT 0,
  p_existing_delivery_discount numeric DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions
AS $function$
BEGIN
  RETURN public.vortex_calculate_delivery_coupon(
    p_store_id, p_coupon_code, p_customer_phone, p_items, p_delivery_fee,
    p_existing_product_discount, p_existing_delivery_discount, 'manual', NULL
  ) - 'customer_key_hash';
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_quote_manual_delivery_coupon(
  uuid, text, text, jsonb, numeric, numeric, numeric
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_quote_manual_delivery_coupon(
  uuid, text, text, jsonb, numeric, numeric, numeric
) TO authenticated;



COMMIT;
