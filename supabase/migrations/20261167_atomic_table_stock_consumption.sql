-- VORTEX FUSION: permite baixa de estoque em comanda finalizada e a inclui
-- na transação atômica de fechamento (venda + KDS + estoque + liberação).
BEGIN;

CREATE OR REPLACE FUNCTION public.rpc_consume_stock_for_order_secure(p_store_id uuid,p_order_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $function$
DECLARE
  v_order public.vortex_kds_orders%ROWTYPE;
  v_recipes jsonb;
  v_order_item jsonb;
  v_recipe jsonb;
  v_ingredient jsonb;
  v_product_id text;
  v_product_name text;
  v_stock_id text;
  v_stock_name text;
  v_stock_unit text;
  v_order_qty numeric;
  v_ingredient_qty numeric;
  v_required_qty numeric;
  v_item_index integer := 0;
  v_ingredient_index integer;
  v_idempotency text;
  v_inserted integer;
  v_total integer := 0;
BEGIN
  IF auth.uid() IS NULL OR NOT public.vortex_user_has_store_access(p_store_id) THEN
    RAISE EXCEPTION 'Acesso não autorizado a este estabelecimento.';
  END IF;

  SELECT * INTO v_order
  FROM public.vortex_kds_orders
  WHERE store_id=p_store_id AND id=p_order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pedido não encontrado.';
  END IF;

  IF v_order.status='preparing' THEN
    IF NOT public.vortex_user_has_permission(p_store_id,'kds.update_status')
       AND NOT public.vortex_user_has_permission(p_store_id,'stock.consume') THEN
      RAISE EXCEPTION 'Seu perfil não pode iniciar o consumo automático de estoque.';
    END IF;
  ELSIF v_order.status='finished' AND COALESCE(v_order.origin,'') ILIKE 'Mesa%' THEN
    IF NOT public.vortex_user_has_permission(p_store_id,'tables.close')
       AND NOT public.vortex_user_has_permission(p_store_id,'kds.update_status')
       AND NOT public.vortex_user_has_permission(p_store_id,'stock.consume') THEN
      RAISE EXCEPTION 'Seu perfil não pode registrar o consumo de estoque desta comanda.';
    END IF;
  ELSE
    RAISE EXCEPTION 'O consumo só pode ser processado em pedidos em preparo ou comandas finalizadas.';
  END IF;

  SELECT data INTO v_recipes
  FROM public.vortex_store_documents
  WHERE store_id=p_store_id AND document_key='recipes';

  IF jsonb_typeof(v_recipes) IS DISTINCT FROM 'array' THEN
    RETURN jsonb_build_object('success',true,'skipped',true,'reason','no_recipes');
  END IF;

  FOR v_order_item IN SELECT value FROM jsonb_array_elements(COALESCE(v_order.items,'[]'::jsonb))
  LOOP
    -- Itens cancelados antes da baixa não podem consumir ingredientes.
    IF COALESCE(v_order_item->>'status','active')='cancelled' THEN
      v_item_index := v_item_index+1;
      CONTINUE;
    END IF;
    v_product_id := COALESCE(v_order_item->>'id',v_order_item->>'productId');
    v_product_name := COALESCE(v_order_item->>'name',v_order_item->>'title','');
    v_order_qty := COALESCE(NULLIF(v_order_item->>'qty','')::numeric,NULLIF(v_order_item->>'quantity','')::numeric,1);
    IF v_order_qty<=0 THEN
      RAISE EXCEPTION 'Quantidade inválida em um item do pedido.';
    END IF;

    SELECT value INTO v_recipe
    FROM jsonb_array_elements(v_recipes)
    WHERE (v_product_id IS NOT NULL AND value->>'productId'=v_product_id)
       OR (COALESCE(value->>'productName','')<>'' AND lower(value->>'productName')=lower(v_product_name))
    LIMIT 1;

    IF v_recipe IS NULL OR jsonb_typeof(v_recipe->'ingredients') IS DISTINCT FROM 'array' THEN
      v_item_index := v_item_index + 1;
      CONTINUE;
    END IF;

    v_ingredient_index := 0;
    FOR v_ingredient IN SELECT value FROM jsonb_array_elements(v_recipe->'ingredients')
    LOOP
      v_stock_id := COALESCE(v_ingredient->>'insumoId',v_ingredient->>'ingredientId');
      v_stock_name := COALESCE(v_ingredient->>'name','');
      v_ingredient_qty := NULLIF(v_ingredient->>'qty','')::numeric;

      IF v_ingredient_qty IS NULL OR v_ingredient_qty<=0 THEN
        RAISE EXCEPTION 'Ficha técnica contém quantidade de ingrediente inválida.';
      END IF;

      SELECT id,unit INTO v_stock_id,v_stock_unit
      FROM public.vortex_stock_items
      WHERE store_id=p_store_id
        AND (
          (v_stock_id IS NOT NULL AND id=v_stock_id)
          OR (v_stock_name<>'' AND lower(name)=lower(v_stock_name))
        )
      LIMIT 1
      FOR UPDATE;

      IF v_stock_id IS NOT NULL THEN
        v_required_qty := v_ingredient_qty*v_order_qty;
        IF (v_ingredient->>'unit' IN ('g','ml')) AND (v_stock_unit IN ('kg','l')) THEN
          v_required_qty := v_required_qty/1000;
        END IF;

        v_idempotency := left(
          'consumption_'||p_order_id||'_item_'||v_item_index||'_ing_'||v_stock_id,180
        );

        INSERT INTO public.vortex_stock_movements(
          store_id,id,order_id,item_id,item_name,type,qty,reason,idempotency_key,created_at
        ) VALUES (
          p_store_id,
          'mov_'||replace(gen_random_uuid()::text,'-',''),
          p_order_id,
          v_stock_id,
          left(COALESCE(v_stock_name,v_stock_id),160),
          'consumption',
          v_required_qty,
          left('Consumo automático - Pedido #'||p_order_id||' ('||v_product_name||')',300),
          v_idempotency,
          now()
        )
        ON CONFLICT (store_id,idempotency_key) DO NOTHING;

        GET DIAGNOSTICS v_inserted = ROW_COUNT;
        IF v_inserted>0 THEN
          UPDATE public.vortex_stock_items
          SET qty=GREATEST(0,COALESCE(qty,0)-v_required_qty),updated_at=now()
          WHERE store_id=p_store_id AND id=v_stock_id;
          v_total := v_total+1;
        END IF;
      END IF;

      v_ingredient_index := v_ingredient_index+1;
    END LOOP;
    v_item_index := v_item_index+1;
  END LOOP;

  RETURN jsonb_build_object('success',true,'skipped',v_total=0,'movements',v_total);
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_consume_stock_for_order_secure(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_consume_stock_for_order_secure(uuid,text) TO authenticated;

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
  v_stock_movements integer := 0;
  v_stock_result jsonb;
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
      v_stock_result := public.rpc_consume_stock_for_order_secure(p_store_id,v_order_id);
      IF COALESCE((v_stock_result->>'success')::boolean,false) IS NOT TRUE THEN
        RAISE EXCEPTION 'A baixa de estoque do pedido % não foi confirmada.',v_order_id;
      END IF;
      v_stock_movements := v_stock_movements + COALESCE((v_stock_result->>'movements')::integer,0);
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
    'cart_released',v_cart_found,
    'stock_movements',v_stock_movements
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_close_table_atomic(uuid,integer,jsonb,text[],text,numeric,numeric) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_close_table_atomic(uuid,text,jsonb,text[],text,numeric,numeric) TO authenticated;

COMMIT;
