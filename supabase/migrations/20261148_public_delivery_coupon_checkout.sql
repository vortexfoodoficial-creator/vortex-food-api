-- VORTEX FOOD
-- Integra cupons no checkout público de delivery sem duplicar a lógica de
-- validação de itens, código de entrega, rate limit e idempotência existente.
-- A taxa de entrega pública ainda não é calculada nesta etapa; por isso
-- cupons de entrega grátis são recusados no canal digital até essa integração.
-- NÃO executar até receber a confirmação de que o pacote de migrações está pronto.

BEGIN;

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
  v_subtotal numeric(12,2);
  v_discount numeric(12,2);
  v_total numeric(12,2);
  v_coupon_id text;
  v_coupon_type text;
  v_customer_hash text;
BEGIN
  -- A função anterior mantém a validação do catálogo, rate limit, código de
  -- confirmação, gravação de venda/pedido e bloqueio idempotente do checkout.
  -- Autoriza os gatilhos de segurança somente durante este checkout público
  -- validado pela RPC SECURITY DEFINER (inclui a inserção inicial da venda,
  -- que ocorre antes da criação da linha correspondente no KDS).
  PERFORM set_config('vortex.public_delivery_checkout_validated', '1', true);

  v_base_result := public.rpc_create_public_delivery_order(
    p_store_id, p_client_name, p_client_phone, p_address, p_payment,
    p_cash_given, p_observation, p_items, p_request_id
  );

  IF v_code = '' THEN
    RETURN v_base_result;
  END IF;

  v_order_id := NULLIF(v_base_result->>'order_id', '');
  IF v_order_id IS NULL THEN
    RAISE EXCEPTION 'Não foi possível identificar o pedido para aplicar o cupom.';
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
    RAISE EXCEPTION 'Pedido não encontrado para concluir a aplicação do cupom.';
  END IF;

  -- Um reenvio idempotente só pode recuperar o mesmo cupom já consumido.
  IF COALESCE((v_base_result->>'duplicate')::boolean, false) THEN
    IF upper(COALESCE(v_sale.coupon_code, '')) <> v_code
       OR NOT EXISTS (
         SELECT 1 FROM public.vortex_discount_redemptions
         WHERE store_id = p_store_id
           AND order_id = v_order_id
           AND discount_kind = 'coupon'
           AND discount_code = v_code
       ) THEN
      RAISE EXCEPTION 'Este pedido já foi enviado anteriormente com outro benefício. Não é possível trocar o cupom após o envio.';
    END IF;

    RETURN v_base_result || jsonb_build_object(
      'total', v_sale.total,
      'discount', v_sale.discount,
      'coupon_code', v_sale.coupon_code,
      'coupon_type', v_sale.coupon_type
    );
  END IF;

  v_quote := public.vortex_calculate_delivery_coupon(
    p_store_id, v_code, p_client_phone, v_sale.items,
    0, 0, 0, 'digital', v_order_id
  );

  IF COALESCE((v_quote->>'coupon_applied')::boolean, false) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'O cupom não pôde ser aplicado ao pedido digital.';
  END IF;

  v_subtotal := COALESCE((v_quote->>'subtotal')::numeric, 0);
  v_discount := COALESCE((v_quote->>'product_discount')::numeric, 0);
  v_total := greatest(0, round(v_subtotal - v_discount, 2));
  v_coupon_id := v_quote->>'coupon_id';
  v_coupon_type := v_quote->>'coupon_type';
  v_customer_hash := NULLIF(v_quote->>'customer_key_hash', '');

  IF p_payment = 'Dinheiro' AND COALESCE(p_cash_given, 0) < v_total THEN
    RAISE EXCEPTION 'O valor informado para pagamento em dinheiro é insuficiente para o total com desconto.';
  END IF;

  UPDATE public.vortex_sales_history
  SET subtotal = v_subtotal,
      discount = v_discount,
      total = v_total,
      delivery_fee = 0,
      delivery_discount = 0,
      coupon_code = v_code,
      coupon_type = v_coupon_type,
      updated_at = now()
  WHERE store_id = p_store_id AND id = v_order_id;

  UPDATE public.vortex_kds_orders
  SET subtotal = v_subtotal,
      discount = v_discount,
      total = v_total,
      delivery_fee = 0,
      delivery_discount = 0,
      coupon_code = v_code,
      coupon_type = v_coupon_type,
      change = CASE WHEN payment = 'Dinheiro'
        THEN greatest(0, COALESCE(cashgiven, 0) - v_total)
        ELSE change END,
      updated_at = now()
  WHERE store_id = p_store_id AND id = v_order_id;

  INSERT INTO public.vortex_discount_redemptions (
    store_id, discount_kind, discount_id, discount_code, order_id, channel,
    customer_key_hash, product_discount, delivery_discount
  ) VALUES (
    p_store_id, 'coupon', v_coupon_id, v_code, v_order_id, 'digital',
    v_customer_hash, v_discount, 0
  )
  ON CONFLICT (store_id, order_id, discount_kind, discount_id) DO NOTHING;

  RETURN v_base_result || jsonb_build_object(
    'total', v_total,
    'subtotal', v_subtotal,
    'discount', v_discount,
    'coupon_code', v_code,
    'coupon_type', v_coupon_type
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_create_public_delivery_order(
  uuid, text, text, text, text, numeric, text, jsonb, uuid, text
) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.rpc_create_public_delivery_order(
  uuid, text, text, text, text, numeric, text, jsonb, uuid, text
) TO anon, authenticated, service_role;

COMMIT;
