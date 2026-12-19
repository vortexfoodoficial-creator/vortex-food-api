-- VORTEX FOOD
-- Finaliza o checkout público com cotação de entrega validada e consumida na mesma transação.
-- Aplicar somente depois das migrações 20261145, 47, 49, 50 e 53, e da Edge Function atualizada.
-- A migração 20261159 (gatilhos de enforcement) permanece por último.

BEGIN;

-- O histórico de vendas também precisa carregar a chave pública de idempotência.
-- Sem esta coluna, o checkout consegue criar o KDS, mas falha ao sincronizar a venda.
ALTER TABLE public.vortex_sales_history
  ADD COLUMN IF NOT EXISTS public_request_id uuid;

CREATE UNIQUE INDEX IF NOT EXISTS vortex_sales_history_public_request_unique
  ON public.vortex_sales_history(store_id,public_request_id)
  WHERE public_request_id IS NOT NULL;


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
  p_coupon_code text,
  p_delivery_quote_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, extensions
AS $function$
DECLARE
  v_base_result jsonb;
  v_order_id text;
  v_order public.vortex_kds_orders%ROWTYPE;
  v_order_items jsonb;
  v_sale public.vortex_sales_history%ROWTYPE;
  v_quote_row public.vortex_delivery_fee_quotes%ROWTYPE;
  v_benefit jsonb;
  v_coupon_code text := upper(btrim(COALESCE(p_coupon_code, '')));
  v_product_discount numeric(12,2) := 0;
  v_delivery_discount numeric(12,2) := 0;
  v_total numeric(12,2);
  v_hash text;
  v_discount_kind text;
  v_discount_id text;
  v_discount_label text;
  v_coupon_type text;
  v_promotion_id text;
  v_promotion_name text;
  v_phone_digits text;
  v_items_hash text;
  v_address text;
BEGIN
  IF p_store_id IS NULL OR p_request_id IS NULL THEN
    RAISE EXCEPTION 'Estabelecimento ou identificador do pedido inválido.';
  END IF;

  -- A RPC-base valida catálogo e idempotência, mas não recebe valores financeiros.
  -- Dinheiro entra provisoriamente como Pix para que o total final seja validado
  -- depois dos descontos de entrega e do cálculo real da taxa.
  PERFORM set_config('vortex.public_delivery_checkout_validated', '1', true);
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
    RAISE EXCEPTION 'Pedido não encontrado para concluir a validação da entrega.';
  END IF;

  v_phone_digits := regexp_replace(COALESCE(p_client_phone, ''), '\D', '', 'g');
  IF length(v_phone_digits) IN (12, 13) AND left(v_phone_digits, 2) = '55' THEN
    v_phone_digits := substr(v_phone_digits, 3);
  END IF;
  v_address := regexp_replace(btrim(COALESCE(p_address, '')), '[[:space:]]+', ' ', 'g');

  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'A lista de produtos do pedido é inválida.';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM (
      SELECT item.value->>'id' AS item_id,
             sum((item.value->>'qty')::integer) AS total_quantity
      FROM jsonb_array_elements(p_items) AS item(value)
      GROUP BY item.value->>'id'
    ) AS grouped_items
    WHERE total_quantity > 30
  ) THEN
    RAISE EXCEPTION 'A quantidade máxima por produto é 30 unidades.';
  END IF;

  SELECT encode(digest(COALESCE(string_agg(octet_length(convert_to(item_id, 'UTF8'))::text || ':' || item_id || ':' || item_qty, '|' ORDER BY item_id COLLATE "C"), ''), 'sha256'), 'hex')
  INTO v_items_hash
  FROM (
    SELECT item.value->>'id' AS item_id,
           sum((item.value->>'qty')::integer)::text AS item_qty
    FROM jsonb_array_elements(p_items) AS item(value)
    GROUP BY item.value->>'id'
  ) AS canonical_items;

  -- Reenvio idempotente: mantém o mesmo cupom/promoção e só devolve o código
  -- se telefone, endereço e cotação consumida coincidirem com o pedido original.
  IF COALESCE((v_base_result->>'duplicate')::boolean, false) THEN
    IF v_coupon_code <> '' THEN
      IF upper(COALESCE(v_sale.coupon_code, '')) <> v_coupon_code
         OR NOT EXISTS (
           SELECT 1 FROM public.vortex_discount_redemptions
           WHERE store_id = p_store_id AND order_id = v_order_id
             AND discount_kind = 'coupon' AND discount_code = v_coupon_code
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

    IF p_delivery_quote_id IS NULL THEN
      RAISE EXCEPTION 'Calcule novamente a taxa de entrega antes de consultar o pedido anterior.';
    END IF;

    SELECT * INTO v_quote_row
    FROM public.vortex_delivery_fee_quotes
    WHERE id = p_delivery_quote_id
      AND store_id = p_store_id
      AND quote_channel = 'public'
      AND user_id IS NULL
      AND public_request_id = p_request_id
      AND customer_phone_hash = encode(digest(v_phone_digits, 'sha256'), 'hex')
      AND items_hash = v_items_hash
      AND address_hash = encode(digest(v_address, 'sha256'), 'hex')
      AND quote_status = 'ready'
      AND (
        (order_id = v_order_id AND consumed_at IS NOT NULL)
        OR (order_id IS NULL AND consumed_at IS NULL AND expires_at > now())
      )
    FOR UPDATE;

    IF NOT FOUND OR round(v_quote_row.subtotal, 2) IS DISTINCT FROM round(v_sale.subtotal, 2) THEN
      RAISE EXCEPTION 'Não foi possível validar a cotação deste pedido anterior. Calcule a entrega novamente.';
    END IF;

    IF v_quote_row.order_id IS NULL THEN
      UPDATE public.vortex_delivery_fee_quotes
      SET consumed_at = now(), order_id = v_order_id
      WHERE id = p_delivery_quote_id
        AND store_id = p_store_id
        AND public_request_id = p_request_id
        AND consumed_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'Esta cotação já foi utilizada em outro pedido.';
      END IF;
    END IF;

    -- Completa a chave de idempotência no histórico da venda também.
    UPDATE public.vortex_sales_history
    SET public_request_id=p_request_id,updated_at=now()
    WHERE store_id=p_store_id AND id=v_order_id
      AND (public_request_id IS NULL OR public_request_id=p_request_id);
    IF NOT FOUND THEN
      RAISE EXCEPTION 'A chave de idempotência deste pedido não pôde ser sincronizada no histórico de vendas.';
    END IF;

    IF jsonb_array_length(p_items) <> jsonb_array_length(v_order.items)
       OR v_order.address IS DISTINCT FROM left(btrim(COALESCE(p_address, '')), 500)
       OR v_order.payment IS DISTINCT FROM p_payment
       OR v_order.observation IS DISTINCT FROM left(trim(COALESCE(p_observation, '')), 500)
       OR v_order.client IS DISTINCT FROM (
         left(trim(COALESCE(p_client_name, '')), 80) || ' (' ||
         left(regexp_replace(COALESCE(p_client_phone, ''), '[^0-9+() -]', '', 'g'), 30) || ')'
       )
       OR v_order.cashgiven IS DISTINCT FROM CASE WHEN p_payment = 'Dinheiro' THEN round(COALESCE(p_cash_given, 0), 2) ELSE 0 END
       OR EXISTS (
         SELECT 1
         FROM jsonb_array_elements(p_items) AS requested(item)
         WHERE NOT EXISTS (
           SELECT 1
           FROM jsonb_array_elements(v_order.items) AS saved(item)
           WHERE saved.item->>'id' = requested.item->>'id'
             AND COALESCE(NULLIF(saved.item->>'qty', '')::integer, 0)
               = COALESCE(NULLIF(requested.item->>'qty', '')::integer, 0)
         )
       ) THEN
      RAISE EXCEPTION 'Este identificador já pertence a outro pedido. Confira os dados antes de reenviar.';
    END IF;

    RETURN v_base_result || jsonb_build_object(
      'subtotal', v_sale.subtotal,
      'discount', COALESCE(v_sale.discount, 0) + COALESCE(v_sale.delivery_discount, 0),
      'product_discount', COALESCE(v_sale.discount, 0),
      'delivery_fee', COALESCE(v_sale.delivery_fee, 0),
      'delivery_discount', COALESCE(v_sale.delivery_discount, 0),
      'courier_due', v_sale.courier_due,
      'total', v_sale.total,
      'coupon_code', v_sale.coupon_code,
      'coupon_type', v_sale.coupon_type,
      'promotion_id', v_sale.promotion_id,
      'promotion_name', v_sale.promotion_name
    );
  END IF;

  SELECT * INTO v_quote_row
  FROM public.vortex_delivery_fee_quotes
  WHERE id = p_delivery_quote_id
    AND store_id = p_store_id
    AND quote_channel = 'public'
    AND user_id IS NULL
    AND public_request_id = p_request_id
    AND customer_phone_hash = encode(digest(v_phone_digits, 'sha256'), 'hex')
    AND items_hash = v_items_hash
  FOR UPDATE;

  IF NOT FOUND
     OR v_quote_row.quote_status <> 'ready'
     OR v_quote_row.expires_at <= now()
     OR v_quote_row.consumed_at IS NOT NULL THEN
    RAISE EXCEPTION 'A cotação da entrega expirou, já foi utilizada ou não pertence a este pedido. Calcule novamente.';
  END IF;

  IF v_address = ''
     OR encode(digest(v_address, 'sha256'), 'hex') IS DISTINCT FROM v_quote_row.address_hash THEN
    RAISE EXCEPTION 'O endereço mudou depois do cálculo da taxa. Atualize a cotação antes de confirmar.';
  END IF;

  IF round(COALESCE(v_sale.subtotal, 0), 2) IS DISTINCT FROM round(v_quote_row.subtotal, 2) THEN
    RAISE EXCEPTION 'Os produtos ou quantidades mudaram depois da cotação. Calcule novamente a entrega.';
  END IF;

  -- Gera identificadores estáveis para cada item do pedido público.
  -- O KDS e a venda recebem exatamente os mesmos itemIds para permitir
  -- cancelamento individual com decisão financeira (cobrar ou conceder).
  SELECT COALESCE(jsonb_agg(
    CASE
      WHEN NULLIF(item.value->>'itemId', '') IS NOT NULL
        OR NULLIF(item.value->>'item_id', '') IS NOT NULL THEN item.value
      ELSE item.value || jsonb_build_object(
        'itemId', v_order_id || '_item_' || item.ordinality::text
      )
    END ORDER BY item.ordinality
  ), '[]'::jsonb)
  INTO v_order_items
  FROM jsonb_array_elements(COALESCE(v_order.items, '[]'::jsonb))
    WITH ORDINALITY AS item(value, ordinality);

  UPDATE public.vortex_kds_orders
  SET items = v_order_items, updated_at = now()
  WHERE store_id = p_store_id AND id = v_order_id;

  UPDATE public.vortex_sales_history
  SET items = v_order_items, updated_at = now()
  WHERE store_id = p_store_id AND id = v_order_id;

  -- Cupom tem prioridade. Sem cupom, avalia-se a melhor promoção automática.
  -- A taxa cobrada do cliente e o repasse ao entregador vêm exclusivamente da cotação.
  IF v_coupon_code <> '' THEN
    v_benefit := public.vortex_calculate_delivery_coupon(
      p_store_id, v_coupon_code, p_client_phone, v_order_items,
      v_quote_row.delivery_fee, 0, v_quote_row.delivery_discount,
      'digital', v_order_id
    );

    IF COALESCE((v_benefit->>'coupon_applied')::boolean, false) IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'O cupom não pôde ser aplicado ao pedido digital.';
    END IF;

    v_discount_kind := 'coupon';
    v_discount_id := v_benefit->>'coupon_id';
    v_discount_label := v_benefit->>'coupon_code';
    v_coupon_type := v_benefit->>'coupon_type';
    v_product_discount := COALESCE((v_benefit->>'product_discount')::numeric, 0);
    v_delivery_discount := COALESCE((v_benefit->>'delivery_discount')::numeric, 0);
    v_hash := NULLIF(v_benefit->>'customer_key_hash', '');
  ELSE
    v_benefit := public.vortex_calculate_automatic_promotion(
      p_store_id, p_client_phone, v_order_items,
      v_quote_row.delivery_fee, v_quote_row.delivery_discount,
      'digital', v_order_id
    );

    IF COALESCE((v_benefit->>'promotion_applied')::boolean, false) THEN
      v_discount_kind := 'promotion';
      v_discount_id := v_benefit->>'promotion_id';
      v_discount_label := v_benefit->>'promotion_name';
      v_promotion_id := v_benefit->>'promotion_id';
      v_promotion_name := v_benefit->>'promotion_name';
      v_coupon_type := 'promotion:' || COALESCE(v_benefit->>'benefit', 'discount');
      v_product_discount := COALESCE((v_benefit->>'product_discount')::numeric, 0);
      v_delivery_discount := COALESCE((v_benefit->>'delivery_discount')::numeric, v_quote_row.delivery_discount);
      v_hash := NULLIF(v_benefit->>'customer_key_hash', '');
    ELSE
      v_delivery_discount := v_quote_row.delivery_discount;
    END IF;
  END IF;

  IF round(COALESCE(NULLIF(v_benefit->>'subtotal', '')::numeric, -1), 2)
       IS DISTINCT FROM round(COALESCE(v_sale.subtotal, 0), 2) THEN
    RAISE EXCEPTION 'Os preços do cardápio mudaram durante a confirmação. Atualize o pedido e calcule a entrega novamente.';
  END IF;

  IF v_product_discount < 0 OR v_product_discount > COALESCE(v_sale.subtotal, 0)
     OR v_delivery_discount < 0 OR v_delivery_discount > v_quote_row.delivery_fee THEN
    RAISE EXCEPTION 'O desconto calculado ultrapassou os limites permitidos.';
  END IF;

  v_total := greatest(0, round(
    COALESCE(v_sale.subtotal, 0) - v_product_discount
    + v_quote_row.delivery_fee - v_delivery_discount, 2
  ));

  IF p_payment = 'Dinheiro' AND COALESCE(p_cash_given, 0) < v_total THEN
    RAISE EXCEPTION 'O valor informado para pagamento em dinheiro é insuficiente para o total com entrega e descontos.';
  END IF;

  UPDATE public.vortex_sales_history
  SET public_request_id = p_request_id,
      subtotal = v_sale.subtotal,
      discount = v_product_discount,
      total = v_total,
      delivery_fee = v_quote_row.delivery_fee,
      delivery_discount = v_delivery_discount,
      courier_due = v_quote_row.courier_due,
      customer_phone = v_phone_digits,
      coupon_code = CASE WHEN v_discount_kind = 'coupon' THEN v_coupon_code ELSE NULL END,
      coupon_type = v_coupon_type,
      paymethod = p_payment,
      pay_method = p_payment,
      promotion_id = v_promotion_id,
      promotion_name = v_promotion_name,
      updated_at = now()
  WHERE store_id = p_store_id AND id = v_order_id;

  UPDATE public.vortex_kds_orders
  SET subtotal = v_sale.subtotal,
      discount = v_product_discount,
      total = v_total,
      delivery_fee = v_quote_row.delivery_fee,
      delivery_discount = v_delivery_discount,
      courier_due = v_quote_row.courier_due,
      coupon_code = CASE WHEN v_discount_kind = 'coupon' THEN v_coupon_code ELSE NULL END,
      coupon_type = v_coupon_type,
      paymethod = p_payment,
      pay_method = p_payment,
      promotion_id = v_promotion_id,
      promotion_name = v_promotion_name,
      payment = p_payment,
      cashgiven = CASE WHEN p_payment = 'Dinheiro' THEN COALESCE(p_cash_given, 0) ELSE cashgiven END,
      change = CASE WHEN p_payment = 'Dinheiro' THEN greatest(0, COALESCE(p_cash_given, 0) - v_total) ELSE change END,
      updated_at = now()
  WHERE store_id = p_store_id AND id = v_order_id;

  IF v_discount_kind IS NOT NULL THEN
    INSERT INTO public.vortex_discount_redemptions (
      store_id, discount_kind, discount_id, discount_code, order_id, channel,
      customer_key_hash, product_discount, delivery_discount
    ) VALUES (
      p_store_id, v_discount_kind, v_discount_id, v_discount_label, v_order_id, 'digital',
      v_hash, v_product_discount, v_delivery_discount
    )
    ON CONFLICT (store_id, order_id, discount_kind, discount_id)
    DO UPDATE SET
      discount_code = EXCLUDED.discount_code,
      customer_key_hash = EXCLUDED.customer_key_hash,
      product_discount = EXCLUDED.product_discount,
      delivery_discount = EXCLUDED.delivery_discount;
  END IF;

  UPDATE public.vortex_delivery_fee_quotes
  SET consumed_at = now(), order_id = v_order_id
  WHERE id = p_delivery_quote_id
    AND store_id = p_store_id
    AND quote_channel = 'public'
    AND public_request_id = p_request_id
    AND consumed_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Esta cotação já foi utilizada em outro pedido.';
  END IF;

  RETURN v_base_result || jsonb_build_object(
    'subtotal', v_sale.subtotal,
    'discount', v_product_discount + v_delivery_discount,
    'product_discount', v_product_discount,
    'delivery_fee', v_quote_row.delivery_fee,
    'delivery_discount', v_delivery_discount,
    'courier_due', v_quote_row.courier_due,
    'total', v_total,
    'coupon_code', CASE WHEN v_discount_kind = 'coupon' THEN v_coupon_code ELSE NULL END,
    'coupon_type', v_coupon_type,
    'promotion_id', v_promotion_id,
    'promotion_name', v_promotion_name
  );
END;
$function$;

-- A Edge Function usa service_role para consultar a disponibilidade e o cardápio
-- público. Essas RPCs retornam somente dados já filtrados para publicação.
GRANT EXECUTE ON FUNCTION public.rpc_get_public_delivery_enabled(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.rpc_get_public_delivery_menu(uuid) TO service_role;

-- As assinaturas antigas permitiam criar pedidos digitais sem uma cotação.
-- A nova assinatura é a única exposta ao navegador; as funções antigas ficam
-- disponíveis apenas para a chamada interna SECURITY DEFINER desta RPC.
REVOKE ALL ON FUNCTION public.rpc_create_public_delivery_order(
  uuid, text, text, text, text, numeric, text, jsonb, uuid, text
) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.rpc_create_public_delivery_order(
  uuid, text, text, text, text, numeric, text, jsonb, uuid
) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.rpc_create_public_delivery_order(
  uuid, text, text, text, text, numeric, text, jsonb, uuid, text, uuid
) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.rpc_create_public_delivery_order(
  uuid, text, text, text, text, numeric, text, jsonb, uuid, text, uuid
) TO anon, authenticated, service_role;

COMMIT;
