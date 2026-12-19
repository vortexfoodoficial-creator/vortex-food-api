-- VORTEX FUSION: aplica permissões no servidor ao cancelamento integral de pedidos.
-- Sincroniza venda/KDS e resolve automaticamente paradas ainda não despachadas.
-- Paradas em rota permanecem para decisão manual de compensação pelo estabelecimento.
BEGIN;

CREATE OR REPLACE FUNCTION public.rpc_cancel_order(
  p_order_id text,
  p_reason text DEFAULT 'Cancelado via Sistema'::text
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $function$
DECLARE
  v_store_id uuid;
  v_membership_count integer;
  v_current_status text;
  v_financial_status text;
  v_order_status text;
  v_order_origin text;
  v_has_sale boolean := false;
  v_has_order boolean := false;
  v_has_route boolean := false;
  v_has_stop boolean := false;
  v_route public.vortex_delivery_routes%ROWTYPE;
  v_stop public.vortex_delivery_route_stops%ROWTYPE;
  v_permission boolean := false;
  v_reason text := left(trim(COALESCE(p_reason,'Cancelado via Sistema')),500);
  v_updated boolean := false;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Autenticação necessária para cancelar pedido.';
  END IF;
  IF NULLIF(trim(COALESCE(p_order_id,'')),'') IS NULL OR v_reason='' THEN
    RAISE EXCEPTION 'Pedido e motivo do cancelamento são obrigatórios.';
  END IF;

  SELECT COUNT(*), MIN(m.store_id::text)::uuid
    INTO v_membership_count, v_store_id
  FROM public.vortex_store_members AS m
  WHERE m.user_id=auth.uid() AND m.status='active';

  IF v_membership_count<>1 OR v_store_id IS NULL THEN
    RAISE EXCEPTION 'Não foi possível identificar uma única loja ativa para esta conta.';
  END IF;

  -- Ordem de bloqueio: rota -> parada -> KDS -> venda. Mantém consistência
  -- com as RPCs que iniciam/alteram rotas e reduz risco de deadlock.
  SELECT r.* INTO v_route
  FROM public.vortex_delivery_routes r
  JOIN public.vortex_delivery_route_stops s
    ON s.store_id=r.store_id AND s.route_id=r.id
  WHERE s.store_id=v_store_id AND s.order_id=p_order_id
    AND s.status IN ('assigned','in_progress','occurrence')
    AND r.status IN ('assigned','in_route')
  ORDER BY r.created_at DESC
  LIMIT 1
  FOR UPDATE OF r;
  v_has_route := FOUND;

  IF v_has_route THEN
    SELECT * INTO v_stop
    FROM public.vortex_delivery_route_stops
    WHERE store_id=v_store_id AND route_id=v_route.id AND order_id=p_order_id
    FOR UPDATE;
    v_has_stop := FOUND;
  END IF;

  SELECT origin,status
    INTO v_order_origin,v_order_status
  FROM public.vortex_kds_orders
  WHERE store_id=v_store_id AND id=p_order_id
  FOR UPDATE;
  v_has_order := FOUND;

  SELECT status,financial_status
    INTO v_current_status,v_financial_status
  FROM public.vortex_sales_history
  WHERE store_id=v_store_id AND id=p_order_id
  FOR UPDATE;
  v_has_sale := FOUND;

  IF NOT v_has_order AND NOT v_has_sale THEN
    RAISE EXCEPTION 'Pedido não encontrado nesta loja.';
  END IF;

  v_order_origin := COALESCE(v_order_origin,'');
  IF v_order_origin='' AND v_has_sale THEN
    SELECT channel INTO v_order_origin
    FROM public.vortex_sales_history
    WHERE store_id=v_store_id AND id=p_order_id;
  END IF;

  IF v_order_origin ILIKE '%Mesa%' THEN
    v_permission := (
      public.vortex_user_has_permission(v_store_id,'tables.close')
      OR public.vortex_user_has_permission(v_store_id,'pdv.cancel')
    );
  ELSIF v_order_origin ILIKE '%Delivery%' THEN
    v_permission := (
      public.vortex_user_has_permission(v_store_id,'delivery.manage')
      OR public.vortex_user_has_permission(v_store_id,'pdv.cancel')
    );
  ELSE
    v_permission := (
      public.vortex_user_has_permission(v_store_id,'kds.cancel')
      OR public.vortex_user_has_permission(v_store_id,'pdv.cancel')
    );
  END IF;

  IF NOT v_permission THEN
    RAISE EXCEPTION 'Seu perfil não possui permissão para cancelar este pedido.';
  END IF;

  IF v_has_sale AND (v_current_status IS DISTINCT FROM 'cancelled' OR v_financial_status IS DISTINCT FROM 'reversed') THEN
    UPDATE public.vortex_sales_history
    SET status='cancelled',
        financial_status='reversed',
        cancellation_reason=v_reason,
        cancelled_at=timezone('utc',now()),
        updated_at=timezone('utc',now())
    WHERE store_id=v_store_id AND id=p_order_id;
    v_updated := v_updated OR FOUND;
  END IF;

  IF v_has_order AND v_order_status IS DISTINCT FROM 'cancelled' THEN
    UPDATE public.vortex_kds_orders
    SET status='cancelled',
        cancellation_reason=v_reason,
        cancelled_at=timezone('utc',now()),
        courier_member_id=NULL,
        courier='',
        updated_at=timezone('utc',now())
    WHERE store_id=v_store_id AND id=p_order_id;
    v_updated := v_updated OR FOUND;
  ELSIF v_has_order THEN
    UPDATE public.vortex_kds_orders
    SET courier_member_id=NULL,courier='',updated_at=timezone('utc',now())
    WHERE store_id=v_store_id AND id=p_order_id
      AND (courier_member_id IS NOT NULL OR COALESCE(courier,'')<>'');
    v_updated := v_updated OR FOUND;
  END IF;

  -- Antes da saída, a parada é cancelada sem compensação e não bloqueia a rota.
  -- Depois da saída, a parada permanece ativa até o proprietário registrar
  -- R$ 0,00, valor parcial ou valor integral na RPC de compensação manual.
  IF v_has_route AND v_has_stop
     AND v_route.status='assigned' AND v_stop.status='assigned' THEN
    UPDATE public.vortex_delivery_route_stops
    SET status='cancelled',
        occurrence_type='order_cancelled_before_dispatch',
        occurrence_notes=v_reason,
        updated_at=now()
    WHERE store_id=v_store_id AND id=v_stop.id;
    v_updated := true;

    INSERT INTO public.vortex_delivery_route_events(
      store_id,route_id,stop_id,order_id,actor_user_id,event_type,details
    ) VALUES (
      v_store_id,v_route.id,v_stop.id,p_order_id,auth.uid(),
      'order_cancelled_before_dispatch',
      jsonb_build_object('reason',v_reason,'compensation_amount',0,'previous_stop_status',v_stop.status)
    );

    IF NOT EXISTS (
      SELECT 1 FROM public.vortex_delivery_route_stops
      WHERE store_id=v_store_id AND route_id=v_route.id
        AND status IN ('assigned','in_progress','occurrence')
    ) THEN
      UPDATE public.vortex_delivery_routes
      SET status='cancelled',cancelled_at=COALESCE(cancelled_at,now()),
          route_version=route_version+1,updated_at=now()
      WHERE store_id=v_store_id AND id=v_route.id;
      UPDATE public.vortex_delivery_courier_presence
      SET status='available',updated_at=now()
      WHERE store_id=v_store_id AND courier_user_id=v_route.courier_user_id;
    ELSE
      UPDATE public.vortex_delivery_routes
      SET route_version=route_version+1,updated_at=now()
      WHERE store_id=v_store_id AND id=v_route.id;
    END IF;
  END IF;

  RETURN json_build_object(
    'success',true,
    'already_cancelled',NOT v_updated,
    'message',CASE WHEN v_updated THEN 'Pedido cancelado e sincronizado com sucesso.' ELSE 'Pedido já estava cancelado.' END
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_cancel_order(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_cancel_order(text,text) TO authenticated;

COMMIT;
