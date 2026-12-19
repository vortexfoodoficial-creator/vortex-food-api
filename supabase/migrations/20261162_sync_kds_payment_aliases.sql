-- VORTEX FUSION: sincroniza aliases financeiros do KDS e grava PDV+KDS atomicamente.
-- Se qualquer lado falhar, PostgreSQL desfaz os dois registros.
BEGIN;

CREATE OR REPLACE FUNCTION public.rpc_create_kds_order(p_store_id uuid,p_order jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog,public,auth
AS $function$
DECLARE
  v_order_id text;
  v_display_id text;
  v_code text;
  v_origin text;
  v_total numeric;
  v_subtotal numeric;
  v_discount numeric;
  v_delivery_fee numeric;
  v_delivery_discount numeric;
  v_courier_due numeric;
  v_coupon_code text;
  v_coupon_type text;
  v_items jsonb;
  v_items_total numeric := 0;
  v_status text;
  v_client text;
  v_address text;
  v_payment text;
  v_cashgiven numeric;
  v_change numeric;
  v_time text;
  v_date date;
  v_observation text;
  v_existing public.vortex_kds_orders%ROWTYPE;
  v_inserted integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.vortex_user_has_store_access(p_store_id) THEN
    RAISE EXCEPTION 'Acesso não autorizado.';
  END IF;
  IF jsonb_typeof(p_order) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Dados do pedido inválidos.';
  END IF;

  v_order_id := NULLIF(BTRIM(p_order->>'id'),'');
  v_display_id := NULLIF(BTRIM(COALESCE(p_order->>'displayId',p_order->>'displayid')),'');
  v_code := NULLIF(BTRIM(COALESCE(p_order->>'code',p_order->>'displayId',p_order->>'displayid')),'');
  v_origin := COALESCE(NULLIF(BTRIM(p_order->>'origin'),''),'Balcão');
  v_total := COALESCE(NULLIF(p_order->>'total','')::numeric,0);
  v_subtotal := COALESCE(NULLIF(p_order->>'subtotal','')::numeric,0);
  v_discount := COALESCE(NULLIF(p_order->>'discount','')::numeric,0);
  v_delivery_fee := COALESCE(NULLIF(p_order->>'delivery_fee','')::numeric,0);
  v_delivery_discount := COALESCE(NULLIF(p_order->>'delivery_discount','')::numeric,0);
  v_courier_due := NULLIF(p_order->>'courier_due','')::numeric;
  v_coupon_code := NULLIF(upper(BTRIM(p_order->>'coupon_code')),'');
  v_coupon_type := NULLIF(BTRIM(p_order->>'coupon_type'),'');
  v_items := COALESCE(p_order->'items','[]'::jsonb);
  v_status := COALESCE(NULLIF(p_order->>'status',''),'new');
  v_client := left(COALESCE(NULLIF(p_order->>'client',''),'Cliente'),180);
  v_address := left(COALESCE(p_order->>'address',''),500);
  v_payment := left(COALESCE(NULLIF(p_order->>'payment',''),NULLIF(p_order->>'paymethod',''),NULLIF(p_order->>'pay_method',''),NULLIF(p_order->>'payMethod',''),'Dinheiro'),80);
  v_cashgiven := COALESCE(NULLIF(COALESCE(p_order->>'cashgiven',p_order->>'cashGiven'),'')::numeric,0);
  v_change := COALESCE(NULLIF(COALESCE(p_order->>'change',p_order->>'changeValue'),'')::numeric,0);
  v_time := left(COALESCE(p_order->>'time',''),20);
  v_date := COALESCE(NULLIF(p_order->>'date','')::date,current_date);
  v_observation := left(COALESCE(p_order->>'observation',''),2000);

  IF v_order_id IS NULL OR length(v_order_id)>120 OR v_total<0
     OR v_subtotal<0 OR v_discount<0 OR v_delivery_fee<0
     OR v_delivery_discount<0 OR v_discount>v_subtotal
     OR v_delivery_discount>v_delivery_fee
     OR (v_courier_due IS NOT NULL AND v_courier_due<0) THEN
    RAISE EXCEPTION 'Identificação ou valores financeiros do pedido inválidos.';
  END IF;
  IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Os itens do pedido precisam estar em uma lista válida.';
  END IF;
  IF v_status NOT IN ('new','received') THEN
    RAISE EXCEPTION 'Status inicial de pedido inválido.';
  END IF;

  SELECT COALESCE(SUM(
    COALESCE(
      NULLIF(x.item->>'total','')::numeric,
      COALESCE(NULLIF(x.item->>'price','')::numeric,0)
        * COALESCE(NULLIF(x.item->>'qty','')::numeric,NULLIF(x.item->>'quantity','')::numeric,1)
    )
  ),0)
  INTO v_items_total
  FROM jsonb_array_elements(v_items) AS x(item);

  IF v_subtotal=0 AND v_items_total>0 THEN
    v_subtotal := v_items_total;
  END IF;
  IF round(v_items_total,2)<>round(v_subtotal,2)
     OR round(v_subtotal-v_discount+v_delivery_fee-v_delivery_discount,2)<>round(v_total,2) THEN
    RAISE EXCEPTION 'O total do pedido não corresponde aos itens, descontos e taxa de entrega.';
  END IF;

  IF v_origin ILIKE '%delivery%' THEN
    IF NOT public.vortex_user_has_permission(p_store_id,'delivery.manage') THEN
      RAISE EXCEPTION 'Seu perfil não pode registrar este pedido de delivery.';
    END IF;
  ELSIF v_origin ILIKE '%mesa%' THEN
    IF NOT (
      public.vortex_user_has_permission(p_store_id,'tables.open')
      OR public.vortex_user_has_permission(p_store_id,'tables.close')
    ) THEN
      RAISE EXCEPTION 'Seu perfil não pode registrar este pedido de mesa.';
    END IF;
  ELSE
    IF NOT public.vortex_user_has_permission(p_store_id,'pdv.sell') THEN
      RAISE EXCEPTION 'Seu perfil não pode registrar este pedido no PDV.';
    END IF;
  END IF;

  INSERT INTO public.vortex_kds_orders(
    store_id,id,origin,client,address,payment,paymethod,pay_method,cashgiven,change,
    time,date,items,total,observation,status,code,"displayId",updated_at,
    subtotal,discount,delivery_fee,delivery_discount,courier_due,coupon_code,coupon_type
  ) VALUES (
    p_store_id,v_order_id,left(v_origin,80),v_client,v_address,v_payment,v_payment,v_payment,
    v_cashgiven,v_change,v_time,v_date,v_items,v_total,v_observation,
    v_status,COALESCE(v_code,''),v_display_id,now(),
    v_subtotal,v_discount,v_delivery_fee,v_delivery_discount,v_courier_due,v_coupon_code,v_coupon_type
  )
  ON CONFLICT (store_id,id) DO NOTHING;

  GET DIAGNOSTICS v_inserted = ROW_COUNT;
  IF v_inserted=0 THEN
    SELECT * INTO v_existing
    FROM public.vortex_kds_orders
    WHERE store_id=p_store_id AND id=v_order_id;

    IF NOT FOUND
       OR v_existing.origin IS DISTINCT FROM left(v_origin,80)
       OR v_existing.client IS DISTINCT FROM v_client
       OR v_existing.address IS DISTINCT FROM v_address
       OR v_existing.payment IS DISTINCT FROM v_payment
       OR (NULLIF(BTRIM(v_existing.paymethod),'') IS NOT NULL AND v_existing.paymethod IS DISTINCT FROM v_payment)
       OR (NULLIF(BTRIM(v_existing.pay_method),'') IS NOT NULL AND v_existing.pay_method IS DISTINCT FROM v_payment)
       OR v_existing.cashgiven IS DISTINCT FROM v_cashgiven
       OR v_existing.change IS DISTINCT FROM v_change
       OR v_existing.time IS DISTINCT FROM v_time
       OR v_existing.date IS DISTINCT FROM v_date
       OR v_existing.items IS DISTINCT FROM v_items
       OR v_existing.total IS DISTINCT FROM v_total
       OR COALESCE(NULLIF(v_existing.subtotal,0),v_items_total) IS DISTINCT FROM v_subtotal
       OR v_existing.discount IS DISTINCT FROM v_discount
       OR v_existing.delivery_fee IS DISTINCT FROM v_delivery_fee
       OR v_existing.delivery_discount IS DISTINCT FROM v_delivery_discount
       OR v_existing.courier_due IS DISTINCT FROM v_courier_due
       OR v_existing.coupon_code IS DISTINCT FROM v_coupon_code
       OR v_existing.coupon_type IS DISTINCT FROM v_coupon_type
       OR v_existing.observation IS DISTINCT FROM v_observation THEN
      RAISE EXCEPTION 'Este identificador já pertence a outro pedido. O registro existente foi preservado.';
    END IF;

    IF NULLIF(BTRIM(v_existing.paymethod),'') IS NULL OR NULLIF(BTRIM(v_existing.pay_method),'') IS NULL THEN
      UPDATE public.vortex_kds_orders
      SET paymethod=COALESCE(NULLIF(BTRIM(paymethod),''),v_payment),
          pay_method=COALESCE(NULLIF(BTRIM(pay_method),''),v_payment)
      WHERE store_id=p_store_id AND id=v_order_id;
    END IF;

    IF (v_existing."displayId" IS NULL OR BTRIM(v_existing."displayId")='')
       AND v_display_id IS NOT NULL THEN
      UPDATE public.vortex_kds_orders
      SET "displayId"=v_display_id
      WHERE store_id=p_store_id AND id=v_order_id;
    END IF;
    IF (v_existing.code IS NULL OR BTRIM(v_existing.code)='')
       AND v_code IS NOT NULL THEN
      UPDATE public.vortex_kds_orders
      SET code=v_code
      WHERE store_id=p_store_id AND id=v_order_id;
    END IF;

    RETURN jsonb_build_object(
      'success',true,
      'order_id',v_order_id,
      'display_id',COALESCE(NULLIF(v_existing."displayId",''),v_display_id),
      'idempotent',true
    );
  END IF;

  RETURN jsonb_build_object('success',true,'order_id',v_order_id,'display_id',v_display_id,'idempotent',false);
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_create_kds_order(uuid,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_create_kds_order(uuid,jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.rpc_create_pdv_order_atomic(
  p_store_id uuid,
  p_sale jsonb,
  p_order jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog,public,auth
AS $function$
DECLARE
  v_sale_id text;
  v_order_id text;
  v_sale_items text[];
  v_order_items text[];
  v_sale_result jsonb;
  v_order_result jsonb;
  v_sale_total numeric;
  v_order_total numeric;
  v_distinct_item_count integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.vortex_user_has_store_access(p_store_id) THEN
    RAISE EXCEPTION 'Acesso ao estabelecimento não autorizado.';
  END IF;
  IF jsonb_typeof(p_sale) IS DISTINCT FROM 'object'
     OR jsonb_typeof(p_order) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Dados da venda e do pedido são obrigatórios.';
  END IF;

  v_sale_id := NULLIF(BTRIM(p_sale->>'id'),'');
  v_order_id := NULLIF(BTRIM(p_order->>'id'),'');
  IF v_sale_id IS NULL OR v_order_id IS NULL OR v_sale_id<>v_order_id THEN
    RAISE EXCEPTION 'Venda e pedido precisam utilizar o mesmo identificador.';
  END IF;

  IF jsonb_typeof(p_sale->'items') IS DISTINCT FROM 'array'
     OR jsonb_typeof(p_order->'items') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Os itens da venda e do KDS precisam ser listas válidas.';
  END IF;

  SELECT array_agg(COALESCE(item->>'itemId',item->>'item_id') ORDER BY ordinality)
    INTO v_sale_items
  FROM jsonb_array_elements(p_sale->'items') WITH ORDINALITY AS x(item,ordinality);

  SELECT array_agg(COALESCE(item->>'itemId',item->>'item_id') ORDER BY ordinality)
    INTO v_order_items
  FROM jsonb_array_elements(p_order->'items') WITH ORDINALITY AS x(item,ordinality);

  IF v_sale_items IS NULL OR v_order_items IS NULL
     OR array_position(v_sale_items,NULL) IS NOT NULL
     OR array_position(v_order_items,NULL) IS NOT NULL
     OR v_sale_items IS DISTINCT FROM v_order_items THEN
    RAISE EXCEPTION 'Os itens da venda e do KDS precisam compartilhar os mesmos itemId, na mesma ordem.';
  END IF;

  SELECT COUNT(DISTINCT item_id) INTO v_distinct_item_count
  FROM unnest(v_sale_items) AS u(item_id);
  IF v_distinct_item_count <> cardinality(v_sale_items) THEN
    RAISE EXCEPTION 'A venda contém itemId duplicado; cada item precisa de um identificador único.';
  END IF;

  v_sale_total := COALESCE(NULLIF(p_sale->>'total','')::numeric,0);
  v_order_total := COALESCE(NULLIF(p_order->>'total','')::numeric,0);
  IF round(v_sale_total,2)<>round(v_order_total,2) THEN
    RAISE EXCEPTION 'O total da venda não corresponde ao total do pedido enviado ao KDS.';
  END IF;

  -- As duas RPCs validam as permissões de venda e KDS. Como são chamadas
  -- dentro desta função, qualquer falha desfaz os dois registros.
  v_sale_result := public.rpc_create_sale(p_store_id,p_sale);
  IF COALESCE((v_sale_result->>'success')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'A venda não foi confirmada pelo servidor.';
  END IF;

  v_order_result := public.rpc_create_kds_order(p_store_id,p_order);
  IF COALESCE((v_order_result->>'success')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'O pedido não foi confirmado pelo KDS.';
  END IF;

  RETURN jsonb_build_object(
    'success',true,
    'order_id',v_sale_id,
    'sale',v_sale_result,
    'kds',v_order_result,
    'idempotent',COALESCE((v_sale_result->>'idempotent')::boolean,false)
      AND COALESCE((v_order_result->>'idempotent')::boolean,false)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_create_pdv_order_atomic(uuid,jsonb,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_create_pdv_order_atomic(uuid,jsonb,jsonb) TO authenticated;

COMMIT;
