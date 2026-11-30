-- VORTEX FOOD: separa valores do pedido de delivery sem alterar o significado
-- de subtotal/discount das vendas antigas.
-- total = subtotal - desconto_produtos + taxa_entrega - desconto_entrega.
-- courier_due é apenas o valor previsto ao entregador; o custo só entra no
-- financeiro pelo ledger de entregas concluídas já existente.

BEGIN;

ALTER TABLE public.vortex_sales_history
  ADD COLUMN IF NOT EXISTS delivery_fee numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS delivery_discount numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS courier_due numeric(12,2),
  ADD COLUMN IF NOT EXISTS coupon_code text,
  ADD COLUMN IF NOT EXISTS coupon_type text;

ALTER TABLE public.vortex_kds_orders
  ADD COLUMN IF NOT EXISTS subtotal numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS discount numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS delivery_fee numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS delivery_discount numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS courier_due numeric(12,2),
  ADD COLUMN IF NOT EXISTS coupon_code text,
  ADD COLUMN IF NOT EXISTS coupon_type text;

CREATE OR REPLACE FUNCTION public.rpc_create_sale(p_store_id uuid,p_sale jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog,public,auth
AS $function$
DECLARE
  v_id text;
  v_display_id text;
  v_channel text;
  v_total numeric;
  v_subtotal numeric;
  v_discount numeric;
  v_delivery_fee numeric;
  v_delivery_discount numeric;
  v_courier_due numeric;
  v_coupon_code text;
  v_coupon_type text;
  v_status text;
  v_financial_status text;
  v_items jsonb;
  v_items_total numeric := 0;
  v_client text;
  v_customer_phone text;
  v_payment text;
  v_date date;
  v_time text;
  v_existing public.vortex_sales_history%ROWTYPE;
  v_inserted integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.vortex_user_has_store_access(p_store_id) THEN
    RAISE EXCEPTION 'Acesso não autorizado.';
  END IF;
  IF jsonb_typeof(p_sale) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Dados da venda inválidos.';
  END IF;

  v_id := NULLIF(BTRIM(p_sale->>'id'),'');
  v_display_id := NULLIF(BTRIM(COALESCE(p_sale->>'display_id',p_sale->>'displayId')),'');
  v_channel := COALESCE(p_sale->>'channel','');
  v_total := COALESCE(NULLIF(p_sale->>'total','')::numeric,0);
  v_subtotal := COALESCE(NULLIF(p_sale->>'subtotal','')::numeric,v_total);
  v_discount := COALESCE(NULLIF(p_sale->>'discount','')::numeric,0);
  v_delivery_fee := COALESCE(NULLIF(p_sale->>'delivery_fee','')::numeric,0);
  v_delivery_discount := COALESCE(NULLIF(p_sale->>'delivery_discount','')::numeric,0);
  v_courier_due := NULLIF(p_sale->>'courier_due','')::numeric;
  v_coupon_code := NULLIF(upper(BTRIM(p_sale->>'coupon_code')),'');
  v_coupon_type := NULLIF(BTRIM(p_sale->>'coupon_type'),'');
  v_status := COALESCE(NULLIF(p_sale->>'status',''),'completed');
  v_financial_status := COALESCE(NULLIF(p_sale->>'financial_status',''),'paid');
  v_items := COALESCE(p_sale->'items','[]'::jsonb);
  v_client := left(COALESCE(p_sale->>'client','Cliente Balcão'),180);
  v_customer_phone := regexp_replace(COALESCE(p_sale->>'customer_phone',p_sale->>'customerPhone',''), '\D', '', 'g');
  v_payment := left(COALESCE(p_sale->>'pay_method',p_sale->>'payMethod',p_sale->>'paymentMethod','PIX'),80);
  v_date := COALESCE(NULLIF(p_sale->>'date','')::date,current_date);
  v_time := left(COALESCE(p_sale->>'time',to_char(now() AT TIME ZONE 'America/Sao_Paulo','HH24:MI')),20);

  IF v_id IS NULL OR length(v_id)>120 OR v_channel='' THEN
    RAISE EXCEPTION 'Identificação ou canal da venda inválido.';
  END IF;
  IF v_total<0 OR v_subtotal<0 OR v_discount<0 OR v_delivery_fee<0
     OR v_delivery_discount<0 OR v_discount>v_subtotal
     OR v_delivery_discount>v_delivery_fee OR (v_courier_due IS NOT NULL AND v_courier_due<0) THEN
    RAISE EXCEPTION 'Valores financeiros da venda inválidos.';
  END IF;
  IF round(v_subtotal-v_discount+v_delivery_fee-v_delivery_discount,2)<>round(v_total,2) THEN
    RAISE EXCEPTION 'O total não corresponde aos produtos, descontos e taxa de entrega.';
  END IF;
  IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Os itens da venda precisam estar em uma lista válida.';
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

  IF round(v_items_total,2)<>round(v_subtotal,2) THEN
    RAISE EXCEPTION 'O subtotal não corresponde à soma dos itens da venda.';
  END IF;
  IF v_status NOT IN ('completed','finished','pending','processing') THEN
    RAISE EXCEPTION 'Status inicial de venda inválido.';
  END IF;
  IF v_financial_status NOT IN ('paid','pending') THEN
    RAISE EXCEPTION 'Situação financeira inicial inválida.';
  END IF;

  IF v_channel ILIKE '%Delivery%' THEN
    IF NOT public.vortex_user_has_permission(p_store_id,'delivery.manage') THEN
      RAISE EXCEPTION 'Seu perfil não pode registrar pedidos de delivery.';
    END IF;
  ELSIF v_channel ILIKE '%Mesa%' THEN
    IF NOT (
      public.vortex_user_has_permission(p_store_id,'tables.open')
      OR public.vortex_user_has_permission(p_store_id,'tables.close')
    ) THEN
      RAISE EXCEPTION 'Seu perfil não pode registrar vendas de mesa.';
    END IF;
  ELSIF NOT public.vortex_user_has_permission(p_store_id,'pdv.sell') THEN
    RAISE EXCEPTION 'Seu perfil não pode registrar vendas no PDV.';
  END IF;

  IF v_discount>0 AND NOT public.vortex_user_has_permission(p_store_id,'pdv.discount') THEN
    RAISE EXCEPTION 'Seu perfil não pode aplicar descontos manuais nos produtos.';
  END IF;

  INSERT INTO public.vortex_sales_history(
    store_id,id,display_id,client,channel,total,subtotal,discount,
    paymethod,pay_method,status,financial_status,date,time,items,
    delivery_fee,delivery_discount,courier_due,coupon_code,coupon_type,customer_phone,updated_at
  ) VALUES (
    p_store_id,v_id,v_display_id,v_client,left(v_channel,80),
    v_total,v_subtotal,v_discount,v_payment,v_payment,
    v_status,v_financial_status,v_date,v_time,v_items,
    v_delivery_fee,v_delivery_discount,v_courier_due,v_coupon_code,v_coupon_type,NULLIF(v_customer_phone,''),now()
  )
  ON CONFLICT (store_id,id) DO NOTHING;

  GET DIAGNOSTICS v_inserted = ROW_COUNT;
  IF v_inserted=0 THEN
    SELECT * INTO v_existing
    FROM public.vortex_sales_history
    WHERE store_id=p_store_id AND id=v_id;

    IF NOT FOUND
       OR v_existing.client IS DISTINCT FROM v_client
       OR v_existing.channel IS DISTINCT FROM left(v_channel,80)
       OR v_existing.total IS DISTINCT FROM v_total
       OR v_existing.subtotal IS DISTINCT FROM v_subtotal
       OR v_existing.discount IS DISTINCT FROM v_discount
       OR v_existing.delivery_fee IS DISTINCT FROM v_delivery_fee
       OR v_existing.delivery_discount IS DISTINCT FROM v_delivery_discount
       OR v_existing.courier_due IS DISTINCT FROM v_courier_due
       OR v_existing.coupon_code IS DISTINCT FROM v_coupon_code
       OR v_existing.coupon_type IS DISTINCT FROM v_coupon_type
       OR v_existing.customer_phone IS DISTINCT FROM NULLIF(v_customer_phone,'')
       OR v_existing.pay_method IS DISTINCT FROM v_payment
       OR v_existing.date::text IS DISTINCT FROM v_date::text
       OR v_existing.time IS DISTINCT FROM v_time
       OR v_existing.items IS DISTINCT FROM v_items THEN
      RAISE EXCEPTION 'Este identificador já pertence a outra venda. O registro existente foi preservado.';
    END IF;

    IF (v_existing.display_id IS NULL OR BTRIM(v_existing.display_id)='')
       AND v_display_id IS NOT NULL THEN
      UPDATE public.vortex_sales_history
      SET display_id=v_display_id
      WHERE store_id=p_store_id AND id=v_id;
    END IF;

    RETURN jsonb_build_object(
      'success',true,'sale_id',v_id,
      'display_id',COALESCE(NULLIF(v_existing.display_id,''),v_display_id),
      'idempotent',true
    );
  END IF;

  RETURN jsonb_build_object('success',true,'sale_id',v_id,'display_id',v_display_id,'idempotent',false);
END;
$function$;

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
  v_payment := left(COALESCE(p_order->>'payment',p_order->>'payMethod','Dinheiro'),80);
  v_cashgiven := COALESCE(NULLIF(p_order->>'cashgiven','')::numeric,0);
  v_change := COALESCE(NULLIF(p_order->>'change','')::numeric,0);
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
    store_id,id,origin,client,address,payment,cashgiven,change,
    time,date,items,total,observation,status,code,"displayId",updated_at,
    subtotal,discount,delivery_fee,delivery_discount,courier_due,coupon_code,coupon_type
  ) VALUES (
    p_store_id,v_order_id,left(v_origin,80),v_client,v_address,v_payment,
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

REVOKE ALL ON FUNCTION public.rpc_create_sale(uuid,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_create_sale(uuid,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_create_kds_order(uuid,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_create_kds_order(uuid,jsonb) TO authenticated;

COMMIT;
