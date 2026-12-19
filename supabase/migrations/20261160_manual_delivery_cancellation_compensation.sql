-- VORTEX FUSION: compensação manual para pedido cancelado após a saída do motoboy.
-- Sem GPS: o estabelecimento registra a decisão comercial e o financeiro mantém trilha auditável.
BEGIN;

ALTER TABLE public.vortex_delivery_courier_ledger
  ADD COLUMN IF NOT EXISTS entry_type text NOT NULL DEFAULT 'delivery',
  ADD COLUMN IF NOT EXISTS entry_at timestamptz,
  ADD COLUMN IF NOT EXISTS decision_notes text;

ALTER TABLE public.vortex_delivery_courier_ledger
  DROP CONSTRAINT IF EXISTS vortex_delivery_courier_ledger_entry_type_check;
ALTER TABLE public.vortex_delivery_courier_ledger
  ADD CONSTRAINT vortex_delivery_courier_ledger_entry_type_check
  CHECK (entry_type IN ('delivery','cancellation_compensation'));

ALTER TABLE public.vortex_delivery_courier_ledger
  ALTER COLUMN entry_at DROP DEFAULT;

UPDATE public.vortex_delivery_courier_ledger
SET entry_at=COALESCE(entry_at,delivered_at,created_at,now())
WHERE entry_at IS NULL;

ALTER TABLE public.vortex_delivery_courier_ledger
  ALTER COLUMN entry_at SET NOT NULL,
  ALTER COLUMN delivered_at DROP NOT NULL;

-- Compatibilidade com a RPC de recuperação histórica: quando um lançamento
-- antigo é reconstruído, a data do evento vem de delivered_at, não do momento
-- em que o ledger foi recuperado.
CREATE OR REPLACE FUNCTION public.vortex_set_delivery_courier_ledger_entry_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public
AS $function$
BEGIN
  IF NEW.entry_at IS NULL THEN
    NEW.entry_at := COALESCE(NEW.delivered_at,NEW.created_at,now());
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS vortex_delivery_courier_ledger_entry_at_sync
  ON public.vortex_delivery_courier_ledger;
CREATE TRIGGER vortex_delivery_courier_ledger_entry_at_sync
BEFORE INSERT ON public.vortex_delivery_courier_ledger
FOR EACH ROW
EXECUTE FUNCTION public.vortex_set_delivery_courier_ledger_entry_at();

REVOKE ALL ON FUNCTION public.vortex_set_delivery_courier_ledger_entry_at()
  FROM PUBLIC,anon,authenticated;

CREATE INDEX IF NOT EXISTS vortex_delivery_courier_ledger_entry_date_idx
  ON public.vortex_delivery_courier_ledger(store_id,entry_at DESC);

CREATE OR REPLACE FUNCTION public.rpc_register_delivery_courier_compensation(
  p_store_id uuid,
  p_route_id uuid,
  p_order_id text,
  p_amount numeric,
  p_notes text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $function$
DECLARE
  v_route public.vortex_delivery_routes%ROWTYPE;
  v_stop public.vortex_delivery_route_stops%ROWTYPE;
  v_order public.vortex_kds_orders%ROWTYPE;
  v_ledger_id uuid;
  v_existing_amount numeric(12,2);
  v_existing_decision boolean := false;
  v_notes text := left(trim(COALESCE(p_notes,'')),500);
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.vortex_user_has_permission(p_store_id,'delivery.dispatch_manage') THEN
    RAISE EXCEPTION 'Seu perfil não pode registrar compensações aos motoboys.';
  END IF;
  IF p_route_id IS NULL OR NULLIF(trim(COALESCE(p_order_id,'')),'') IS NULL
     OR p_amount IS NULL OR p_amount<0 OR p_amount>10000
     OR length(COALESCE(p_notes,''))>500 THEN
    RAISE EXCEPTION 'Pedido, valor ou observação da compensação inválidos.';
  END IF;

  SELECT * INTO v_route
  FROM public.vortex_delivery_routes
  WHERE store_id=p_store_id AND id=p_route_id
  FOR UPDATE;
  IF NOT FOUND OR v_route.started_at IS NULL THEN
    RAISE EXCEPTION 'A rota não possui saída registrada. Não cabe compensação por cancelamento após despacho.';
  END IF;
  IF v_route.status NOT IN ('in_route','completed') THEN
    RAISE EXCEPTION 'A rota não está em uma situação válida para resolver o cancelamento.';
  END IF;

  SELECT * INTO v_stop
  FROM public.vortex_delivery_route_stops
  WHERE store_id=p_store_id AND route_id=p_route_id AND order_id=p_order_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Parada da rota não encontrada.';
  END IF;

  -- Reenvio após timeout devolve a decisão já registrada, inclusive R$ 0,00.
  IF v_stop.status='cancelled' AND v_stop.occurrence_type='order_cancelled_after_dispatch' THEN
    SELECT (details->>'compensation_amount')::numeric
      INTO v_existing_amount
    FROM public.vortex_delivery_route_events
    WHERE store_id=p_store_id AND route_id=p_route_id AND stop_id=v_stop.id
      AND event_type='order_cancelled_after_dispatch'
    ORDER BY created_at DESC
    LIMIT 1;
    v_existing_decision := FOUND;
    IF v_existing_decision THEN
      SELECT id INTO v_ledger_id
      FROM public.vortex_delivery_courier_ledger
      WHERE store_id=p_store_id AND stop_id=v_stop.id;
      RETURN jsonb_build_object(
        'success',true,'already_registered',true,'stop_id',v_stop.id,
        'order_id',p_order_id,'compensation_amount',COALESCE(v_existing_amount,0),
        'ledger_id',v_ledger_id,'stop_status','cancelled'
      );
    END IF;
  END IF;

  IF v_stop.status NOT IN ('in_progress','occurrence','returned') THEN
    RAISE EXCEPTION 'A parada precisa estar em andamento, em ocorrência ou ter sido registrada como retorno.';
  END IF;

  SELECT * INTO v_order
  FROM public.vortex_kds_orders
  WHERE store_id=p_store_id AND id=p_order_id
  FOR UPDATE;
  IF NOT FOUND OR v_order.status<>'cancelled' THEN
    RAISE EXCEPTION 'O pedido precisa estar cancelado no KDS antes de registrar a compensação.';
  END IF;
  IF v_route.courier_user_id IS NULL THEN
    RAISE EXCEPTION 'Não foi possível identificar o entregador responsável pela rota.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.vortex_delivery_courier_ledger
    WHERE store_id=p_store_id AND stop_id=v_stop.id
  ) THEN
    RAISE EXCEPTION 'Já existe um lançamento financeiro para esta parada. Atualize o extrato antes de tentar novamente.';
  END IF;

  -- Valor zero também é auditado no evento, mas não cria uma dívida artificial no extrato.
  IF round(p_amount,2)>0 THEN
    INSERT INTO public.vortex_delivery_courier_ledger(
      store_id,stop_id,route_id,order_id,courier_user_id,amount,rule_label,
      distance_km,delivered_at,entry_type,entry_at,decision_notes
    ) VALUES (
      p_store_id,v_stop.id,p_route_id,p_order_id,v_route.courier_user_id,
      round(p_amount,2),'Compensação manual por cancelamento após saída',
      NULL,NULL,'cancellation_compensation',now(),NULLIF(v_notes,'')
    )
    RETURNING id INTO v_ledger_id;
  END IF;

  UPDATE public.vortex_delivery_route_stops
  SET status='cancelled',
      occurrence_type='order_cancelled_after_dispatch',
      occurrence_notes=CASE WHEN v_notes='' THEN occurrence_notes ELSE v_notes END,
      updated_at=now()
  WHERE store_id=p_store_id AND id=v_stop.id;

  UPDATE public.vortex_kds_orders
  SET courier_member_id=NULL,courier='',updated_at=now()
  WHERE store_id=p_store_id AND id=p_order_id;

  INSERT INTO public.vortex_delivery_route_events(
    store_id,route_id,stop_id,order_id,actor_user_id,event_type,details
  ) VALUES (
    p_store_id,p_route_id,v_stop.id,p_order_id,auth.uid(),
    'order_cancelled_after_dispatch',
    jsonb_build_object(
      'compensation_amount',round(p_amount,2),
      'compensation_decision',CASE WHEN round(p_amount,2)=0 THEN 'none' ELSE 'manual' END,
      'ledger_id',v_ledger_id,
      'notes',v_notes,
      'previous_stop_status',v_stop.status,
      'courier_user_id',v_route.courier_user_id
    )
  );

  IF NOT EXISTS (
    SELECT 1 FROM public.vortex_delivery_route_stops
    WHERE store_id=p_store_id AND route_id=p_route_id
      AND status IN ('assigned','in_progress','occurrence')
  ) THEN
    UPDATE public.vortex_delivery_routes
    SET status='completed',completed_at=COALESCE(completed_at,now()),
        route_version=route_version+1,updated_at=now()
    WHERE store_id=p_store_id AND id=p_route_id;
    UPDATE public.vortex_delivery_courier_presence
    SET status='available',updated_at=now()
    WHERE store_id=p_store_id AND courier_user_id=v_route.courier_user_id;
  ELSE
    UPDATE public.vortex_delivery_routes
    SET route_version=route_version+1,updated_at=now()
    WHERE store_id=p_store_id AND id=p_route_id;
  END IF;

  RETURN jsonb_build_object(
    'success',true,'stop_id',v_stop.id,'order_id',p_order_id,
    'compensation_amount',round(p_amount,2),
    'ledger_id',v_ledger_id,
    'stop_status','cancelled'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.rpc_get_delivery_courier_earnings(
  p_store_id uuid,p_start_date date,p_end_date date,p_courier_user_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $function$
DECLARE v_is_courier boolean; v_result jsonb;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Sessão não autenticada.'; END IF;
  v_is_courier := EXISTS(
    SELECT 1 FROM public.vortex_store_members
    WHERE store_id=p_store_id AND user_id=auth.uid()
      AND status='active' AND profile_key='delivery'
  );
  IF v_is_courier THEN
    IF NOT public.vortex_user_has_permission(p_store_id,'delivery.route_view') THEN
      RAISE EXCEPTION 'Seu perfil não pode consultar o extrato de entregas.';
    END IF;
    IF p_courier_user_id IS NOT NULL AND p_courier_user_id<>auth.uid() THEN
      RAISE EXCEPTION 'Você só pode consultar seu próprio extrato.';
    END IF;
  ELSIF NOT public.vortex_user_has_permission(p_store_id,'delivery.dispatch_view') THEN
    RAISE EXCEPTION 'Seu perfil não pode consultar os repasses dos motoboys.';
  END IF;
  IF p_start_date IS NULL OR p_end_date IS NULL OR p_start_date>p_end_date
     OR p_end_date-p_start_date>366 THEN
    RAISE EXCEPTION 'Período inválido. Consulte no máximo 12 meses por vez.';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id',l.id,'stop_id',l.stop_id,'route_id',l.route_id,'order_id',l.order_id,
    'display_id',o."displayId",'courier_user_id',l.courier_user_id,
    'courier_name',COALESCE(NULLIF(m.display_name,''),NULLIF(u.raw_user_meta_data->>'display_name',''),'Motoboy'),
    'amount',l.amount,'rule_label',l.rule_label,'distance_km',l.distance_km,
    'entry_type',l.entry_type,'entry_at',l.entry_at,'decision_notes',l.decision_notes,
    'delivered_at',l.delivered_at,'payout_status',l.payout_status,
    'paid_at',l.paid_at,'paid_by_user_id',l.paid_by_user_id,
    'payment_method',l.payment_method,'payment_reference',l.payment_reference,
    'payment_notes',l.payment_notes
  ) ORDER BY l.entry_at DESC),'[]'::jsonb)
  INTO v_result
  FROM public.vortex_delivery_courier_ledger l
  LEFT JOIN public.vortex_kds_orders o ON o.store_id=l.store_id AND o.id=l.order_id
  LEFT JOIN auth.users u ON u.id=l.courier_user_id
  LEFT JOIN public.vortex_store_members m ON m.store_id=l.store_id AND m.user_id=l.courier_user_id
  WHERE l.store_id=p_store_id
    AND l.entry_at >= (p_start_date::timestamp AT TIME ZONE 'America/Sao_Paulo')
    AND l.entry_at < ((p_end_date+1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
    AND (v_is_courier OR p_courier_user_id IS NULL OR l.courier_user_id=p_courier_user_id)
    AND (NOT v_is_courier OR l.courier_user_id=auth.uid());
  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_register_delivery_courier_compensation(uuid,uuid,text,numeric,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_register_delivery_courier_compensation(uuid,uuid,text,numeric,text) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_get_delivery_courier_earnings(uuid,date,date,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_get_delivery_courier_earnings(uuid,date,date,uuid) TO authenticated;

COMMIT;
