-- VORTEX FUSION: fecha uma comanda em uma única transação.
-- Histórico de venda, finalização/pagamento dos pedidos KDS e liberação da comanda
-- são confirmados juntos. Falha em qualquer etapa desfaz todas as alterações.
BEGIN;

CREATE OR REPLACE FUNCTION public.rpc_close_table_atomic(
  p_store_id uuid,
  p_table_number integer,
  p_sale jsonb,
  p_order_ids text[],
  p_payment_method text,
  p_cashgiven numeric DEFAULT 0,
  p_change numeric DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog,public,auth
AS $function$
DECLARE
  v_sale_id text;
  v_table_number integer;
  v_table_digits text;
  v_payment text;
  v_cashgiven numeric(14,2);
  v_change numeric(14,2);
  v_sale_total numeric(14,2);
  v_sale_result jsonb;
  v_cart_data jsonb;
  v_pending_sale_id text;
  v_order_id text;
  v_order public.vortex_kds_orders%ROWTYPE;
  v_order_digits text;
  v_orders_updated integer := 0;
  v_cart_found boolean := false;
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.vortex_user_has_store_access(p_store_id)
     OR NOT public.vortex_user_has_permission(p_store_id,'tables.close') THEN
    RAISE EXCEPTION 'Acesso não autorizado para fechar esta comanda.';
  END IF;

  v_table_number := p_table_number;
  v_sale_id := NULLIF(BTRIM(p_sale->>'id'),'');
  IF v_table_number IS NULL OR v_table_number NOT BETWEEN 1 AND 200 OR v_sale_id IS NULL THEN
    RAISE EXCEPTION 'Número da mesa e identificador da venda são obrigatórios.';
  END IF;
  IF jsonb_typeof(p_sale) IS DISTINCT FROM 'object'
     OR jsonb_typeof(p_sale->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Dados da venda inválidos.';
  END IF;
  IF p_order_ids IS NULL OR cardinality(p_order_ids)=0 THEN
    RAISE EXCEPTION 'Nenhum pedido KDS foi vinculado a esta comanda.';
  END IF;
  IF cardinality(p_order_ids) <> (
    SELECT COUNT(DISTINCT order_id) FROM unnest(p_order_ids) AS x(order_id)
  ) THEN
    RAISE EXCEPTION 'A lista de pedidos KDS contém identificadores duplicados.';
  END IF;

  IF COALESCE(p_sale->>'channel','') NOT ILIKE 'Mesa%' THEN
    RAISE EXCEPTION 'A venda enviada não pertence ao fluxo de comandas.';
  END IF;

  -- Bloqueia a comanda e garante que a tentativa ainda corresponde ao snapshot
  -- pendente que foi salvo antes do fechamento. Uma repetição após commit pode
  -- encontrar a comanda já removida e continua idempotente.
  SELECT cart_data INTO v_cart_data
  FROM public.vortex_table_carts
  WHERE store_id=p_store_id AND table_number=v_table_number
  FOR UPDATE;
  v_cart_found := FOUND;
  IF v_cart_found THEN
    v_pending_sale_id := NULLIF(v_cart_data #>> '{pendingSale,id}','');
    IF v_pending_sale_id IS DISTINCT FROM v_sale_id THEN
      RAISE EXCEPTION 'A comanda foi alterada ou pertence a outro fechamento. Atualize a mesa antes de tentar novamente.';
    END IF;
    IF jsonb_typeof(v_cart_data->'orderIds') IS DISTINCT FROM 'array'
       OR COALESCE((
         SELECT array_agg(order_id ORDER BY order_id)
         FROM jsonb_array_elements_text(v_cart_data->'orderIds') AS x(order_id)
       ),ARRAY[]::text[]) IS DISTINCT FROM COALESCE((
         SELECT array_agg(order_id ORDER BY order_id)
         FROM unnest(p_order_ids) AS x(order_id)
       ),ARRAY[]::text[]) THEN
      RAISE EXCEPTION 'Os pedidos KDS da comanda mudaram. Atualize a mesa antes de tentar novamente.';
    END IF;
  END IF;

  v_payment := left(NULLIF(BTRIM(COALESCE(p_payment_method,'')),''),80);
  IF v_payment IS NULL THEN
    RAISE EXCEPTION 'Informe a forma de pagamento.';
  END IF;
  v_sale_total := COALESCE(NULLIF(p_sale->>'total','')::numeric,0);
  IF v_sale_total < 0 THEN
    RAISE EXCEPTION 'O total da venda não pode ser negativo.';
  END IF;

  IF lower(v_payment)='dinheiro' THEN
    v_cashgiven := GREATEST(COALESCE(p_cashgiven,0),0);
    v_change := GREATEST(COALESCE(p_change,0),0);
    IF v_cashgiven + 0.01 < v_sale_total THEN
      RAISE EXCEPTION 'O valor recebido em dinheiro é menor que o total da comanda.';
    END IF;
    IF round(v_change,2) <> round(GREATEST(v_cashgiven-v_sale_total,0),2) THEN
      RAISE EXCEPTION 'O troco informado não corresponde ao valor recebido e ao total.';
    END IF;
  ELSE
    v_cashgiven := 0;
    v_change := 0;
  END IF;

  v_sale_result := public.rpc_create_sale(p_store_id,p_sale);
  IF COALESCE((v_sale_result->>'success')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'O histórico de vendas não confirmou o fechamento.';
  END IF;

  v_table_digits := regexp_replace(v_table_number::text,'[^0-9]','','g');
  FOREACH v_order_id IN ARRAY p_order_ids LOOP
    SELECT * INTO v_order
    FROM public.vortex_kds_orders
    WHERE store_id=p_store_id AND id=v_order_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Pedido KDS % não encontrado nesta loja.',v_order_id;
    END IF;
    IF COALESCE(v_order.origin,'') NOT ILIKE 'Mesa%' THEN
      RAISE EXCEPTION 'Pedido KDS % não pertence a uma mesa.',v_order_id;
    END IF;

    v_order_digits := regexp_replace(COALESCE(v_order.origin,''),'[^0-9]','','g');
    IF v_table_digits<>'' AND v_order_digits<>'' THEN
      IF ltrim(v_table_digits,'0') IS DISTINCT FROM ltrim(v_order_digits,'0') THEN
        RAISE EXCEPTION 'Pedido KDS % pertence a outra mesa.',v_order_id;
      END IF;
    ELSIF lower(BTRIM(v_order.origin)) <> lower('Mesa '||v_table_number::text) THEN
      RAISE EXCEPTION 'Pedido KDS % pertence a outra mesa.',v_order_id;
    END IF;

    IF v_order.status <> 'cancelled' THEN
      UPDATE public.vortex_kds_orders
      SET status='finished',
          payment=v_payment,
          paymethod=v_payment,
          pay_method=v_payment,
          cashgiven=v_cashgiven,
          change=v_change,
          updated_at=now(),
          updated_by=auth.uid()
      WHERE store_id=p_store_id AND id=v_order_id;
      v_orders_updated := v_orders_updated + 1;
    END IF;
  END LOOP;

  IF v_cart_found THEN
    DELETE FROM public.vortex_table_carts
    WHERE store_id=p_store_id AND table_number=v_table_number;
  END IF;

  RETURN jsonb_build_object(
    'success',true,
    'sale',v_sale_result,
    'orders_updated',v_orders_updated,
    'table_number',v_table_number,
    'cart_released',v_cart_found
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_close_table_atomic(uuid,integer,jsonb,text[],text,numeric,numeric)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_close_table_atomic(uuid,text,jsonb,text[],text,numeric,numeric)
  TO authenticated;

COMMIT;
