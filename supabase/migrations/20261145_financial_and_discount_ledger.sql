-- VORTEX FOOD: estrutura financeira, ledger de descontos e estorno transacional.

BEGIN;

-- Mantém a taxa cobrada do cliente separada do repasse ao entregador.


-- VORTEX FOOD: estrutura financeira, ledger de descontos e estorno transacional.
-- Mantém a taxa cobrada do cliente separada do repasse ao entregador.

ALTER TABLE public.vortex_sales_history
  ADD COLUMN IF NOT EXISTS delivery_fee numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS delivery_discount numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS courier_due numeric(12,2),
  ADD COLUMN IF NOT EXISTS coupon_code text,
  ADD COLUMN IF NOT EXISTS coupon_type text,
  ADD COLUMN IF NOT EXISTS customer_phone text;

ALTER TABLE public.vortex_kds_orders
  ADD COLUMN IF NOT EXISTS subtotal numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS discount numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS delivery_fee numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS delivery_discount numeric(12,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS courier_due numeric(12,2),
  ADD COLUMN IF NOT EXISTS coupon_code text,
  ADD COLUMN IF NOT EXISTS coupon_type text,
  ADD COLUMN IF NOT EXISTS paymethod text,
  ADD COLUMN IF NOT EXISTS pay_method text;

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

-- Ledger central e protegido de cupons e promoções.
-- VORTEX FOOD
-- Ledger central e idempotente de cupons e promoções aplicados aos pedidos.
-- Esta migration cria somente a estrutura. O consumo será gravado pelas RPCs
-- transacionais de criação de pedido, nunca diretamente pelo navegador.
-- NÃO executar antes de concluir e revisar a integração das RPCs.


CREATE TABLE IF NOT EXISTS public.vortex_discount_redemptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id uuid NOT NULL
    REFERENCES public.vortex_stores(id) ON DELETE CASCADE,
  discount_kind text NOT NULL
    CHECK (discount_kind IN ('coupon', 'promotion')),
  discount_id text NOT NULL,
  discount_code text,
  order_id text NOT NULL,
  channel text NOT NULL
    CHECK (channel IN ('manual', 'digital')),
  customer_key_hash text,
  product_discount numeric(12,2) NOT NULL DEFAULT 0
    CHECK (product_discount >= 0),
  delivery_discount numeric(12,2) NOT NULL DEFAULT 0
    CHECK (delivery_discount >= 0),
  redeemed_at timestamptz NOT NULL DEFAULT now(),
  reversed_at timestamptz,
  CONSTRAINT vortex_discount_redemptions_order_discount_key
    UNIQUE (store_id, order_id, discount_kind, discount_id)
);

-- Contagem total por benefício e loja.
CREATE INDEX IF NOT EXISTS idx_vortex_discount_redemptions_usage
  ON public.vortex_discount_redemptions
    (store_id, discount_kind, discount_id, redeemed_at);

-- Contagem por cliente sem armazenar telefone em texto puro.
CREATE INDEX IF NOT EXISTS idx_vortex_discount_redemptions_customer_usage
  ON public.vortex_discount_redemptions
    (store_id, discount_kind, discount_id, customer_key_hash, redeemed_at)
  WHERE customer_key_hash IS NOT NULL;

-- O ledger não pode ser lido nem alterado diretamente pelo cliente.
-- As futuras RPCs SECURITY DEFINER serão responsáveis por validar e gravar.
ALTER TABLE public.vortex_discount_redemptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.vortex_discount_redemptions FROM PUBLIC, anon, authenticated;

COMMENT ON TABLE public.vortex_discount_redemptions IS
  'Registro transacional de cupons e promoções resgatados; limites de uso devem ser calculados por esta tabela, não pelo contador editável do catálogo.';

COMMENT ON COLUMN public.vortex_discount_redemptions.customer_key_hash IS
  'Hash SHA-256 do identificador normalizado do cliente; não armazenar telefone em texto puro.';

COMMENT ON CONSTRAINT vortex_discount_redemptions_order_discount_key
  ON public.vortex_discount_redemptions IS
  'Impede contabilizar duas vezes o mesmo benefício no mesmo pedido em reenvios idempotentes.';

-- Reverte o resgate sem apagar o histórico quando venda ou pedido KDS é cancelado.
-- VORTEX FOOD
-- Preserva o histórico de resgates, mas devolve a utilização disponível
-- quando a venda é cancelada/revertida.
-- NÃO executar até receber a confirmação de que o pacote de migrações está pronto.


ALTER TABLE public.vortex_discount_redemptions
  ADD COLUMN IF NOT EXISTS reversed_at timestamptz;

CREATE OR REPLACE FUNCTION public.vortex_sync_discount_redemption_reversal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $function$
BEGIN
  IF lower(COALESCE(NEW.status, '')) IN ('cancelled', 'canceled')
     OR lower(COALESCE(NEW.financial_status, '')) = 'reversed' THEN
    UPDATE public.vortex_discount_redemptions
    SET reversed_at = COALESCE(reversed_at, now())
    WHERE store_id = NEW.store_id
      AND order_id = NEW.id
      AND reversed_at IS NULL;
  ELSIF lower(COALESCE(OLD.status, '')) IN ('cancelled', 'canceled')
     OR lower(COALESCE(OLD.financial_status, '')) = 'reversed' THEN
    UPDATE public.vortex_discount_redemptions AS r
    SET reversed_at = NULL
    WHERE r.store_id = NEW.store_id
      AND r.order_id = NEW.id
      AND r.reversed_at IS NOT NULL
      AND NOT EXISTS (
        SELECT 1
        FROM public.vortex_kds_orders AS k
        WHERE k.store_id = NEW.store_id
          AND k.id = NEW.id
          AND lower(COALESCE(k.status, '')) IN ('cancelled', 'canceled')
      );
  END IF;

  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS vortex_discount_redemptions_reversal_sync
  ON public.vortex_sales_history;

CREATE TRIGGER vortex_discount_redemptions_reversal_sync
AFTER UPDATE OF status, financial_status
ON public.vortex_sales_history
FOR EACH ROW
WHEN (
  OLD.status IS DISTINCT FROM NEW.status
  OR OLD.financial_status IS DISTINCT FROM NEW.financial_status
)
EXECUTE FUNCTION public.vortex_sync_discount_redemption_reversal();

REVOKE ALL ON FUNCTION public.vortex_sync_discount_redemption_reversal() FROM PUBLIC, anon, authenticated;

COMMENT ON COLUMN public.vortex_discount_redemptions.reversed_at IS
  'Quando preenchido, o resgate continua no histórico, mas deixa de consumir o limite do cupom.';


-- O KDS também é atualizado em fluxos de cancelamento do Delivery.
-- Este gatilho cobre o caso em que o status do pedido muda antes/sem a
-- atualização correspondente do histórico financeiro.
CREATE OR REPLACE FUNCTION public.vortex_sync_discount_redemption_reversal_from_kds()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $function$
BEGIN
  IF lower(COALESCE(NEW.status, '')) IN ('cancelled', 'canceled') THEN
    UPDATE public.vortex_discount_redemptions
    SET reversed_at = COALESCE(reversed_at, now())
    WHERE store_id = NEW.store_id
      AND order_id = NEW.id
      AND reversed_at IS NULL
      -- O KDS também usa status cancelled quando todos os itens são retirados
      -- da produção, inclusive com decisão de continuar cobrando. Nesse caso,
      -- a venda financeira permanece ativa e o benefício não deve ser estornado.
      AND NOT EXISTS (
        SELECT 1
        FROM public.vortex_sales_history AS s
        WHERE s.store_id = NEW.store_id
          AND s.id = NEW.id
          AND lower(COALESCE(s.status, '')) NOT IN ('cancelled', 'canceled')
          AND lower(COALESCE(s.financial_status, '')) <> 'reversed'
          -- Se todos os itens foram dispensados da cobrança, o pedido não
          -- gerou venda: o resgate deve voltar a consumir limite zero.
          AND EXISTS (
            SELECT 1
            FROM jsonb_array_elements(
              CASE WHEN jsonb_typeof(s.items) = 'array' THEN s.items ELSE '[]'::jsonb END
            ) AS item(value)
            WHERE COALESCE(item.value->>'billingStatus', 'charge') <> 'waive'
          )
      );
  ELSIF lower(COALESCE(OLD.status, '')) IN ('cancelled', 'canceled') THEN
    UPDATE public.vortex_discount_redemptions AS r
    SET reversed_at = NULL
    WHERE r.store_id = NEW.store_id
      AND r.order_id = NEW.id
      AND r.reversed_at IS NOT NULL
      AND NOT EXISTS (
        SELECT 1
        FROM public.vortex_sales_history AS s
        WHERE s.store_id = NEW.store_id
          AND s.id = NEW.id
          AND (
            lower(COALESCE(s.status, '')) IN ('cancelled', 'canceled')
            OR lower(COALESCE(s.financial_status, '')) = 'reversed'
          )
      );
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS vortex_kds_discount_redemptions_reversal_sync
  ON public.vortex_kds_orders;

CREATE TRIGGER vortex_kds_discount_redemptions_reversal_sync
AFTER UPDATE OF status
ON public.vortex_kds_orders
FOR EACH ROW
WHEN (OLD.status IS DISTINCT FROM NEW.status)
EXECUTE FUNCTION public.vortex_sync_discount_redemption_reversal_from_kds();

REVOKE ALL ON FUNCTION public.vortex_sync_discount_redemption_reversal_from_kds()
  FROM PUBLIC, anon, authenticated;

COMMIT;
