-- VORTEX FOOD: restaura os dados financeiros e de pagamento nas consultas das rotas.
-- A migração 20261143 redefiniu estas RPCs e deixou de retornar campos que as telas
-- do estabelecimento e do motoboy já utilizam.
BEGIN;

CREATE OR REPLACE FUNCTION public.rpc_get_my_delivery_routes(p_store_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $function$
DECLARE
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.vortex_user_has_permission(p_store_id,'delivery.route_view') THEN
    RAISE EXCEPTION 'Seu perfil não pode consultar o painel de rotas.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.vortex_store_members
    WHERE store_id=p_store_id AND user_id=auth.uid() AND status='active' AND profile_key='delivery'
  ) THEN
    RAISE EXCEPTION 'Esta operação é exclusiva da conta de motoboy.';
  END IF;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id',r.id,'status',r.status,'route_version',r.route_version,
      'assigned_at',r.assigned_at,'started_at',r.started_at,'completed_at',r.completed_at,'notes',r.notes,
      'stops',COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'stop_id',s.id,'order_id',s.order_id,'sequence_number',s.sequence_number,'stop_status',s.status,
          'occurrence_type',s.occurrence_type,'occurrence_notes',s.occurrence_notes,
          'promised_delivery_at',s.promised_delivery_at,'started_at',s.started_at,'delivered_at',s.delivered_at,
          'distance_km',s.distance_km,
          'courier_payment_amount',s.courier_payment_amount,
          'courier_payment_rule_label',s.courier_payment_rule_label,
          'delivered_by_user_id',s.delivered_by_user_id,
          'display_id',o."displayId",
          'customer_name',regexp_replace(COALESCE(o.client,''),' \\([^()]*\\)$',''),
          'customer_phone',COALESCE((regexp_match(COALESCE(o.client,''),'\\(([^()]*)\\)$'))[1],''),
          'address',o.address,
          'destination_longitude',s.destination_longitude,'destination_latitude',s.destination_latitude,
          'location_precision',s.location_precision,'location_source',s.location_source,
          'location_confirmed_at',s.location_confirmed_at,'location_confirmed_by',s.location_confirmed_by,
          'items',o.items,'payment_method',o.payment,'payment_status',o.payment_status,
          'requires_customer_code',COALESCE(o.origin,'') ILIKE '%online%',
          'amount_due',o.total,'cash_given',o.cashgiven,'change',o.change,'observation',o.observation,
          'order_status',o.status,'order_date',o.date,'order_time',o.time
        ) ORDER BY s.sequence_number)
        FROM public.vortex_delivery_route_stops s
        JOIN public.vortex_kds_orders o ON o.store_id=s.store_id AND o.id=s.order_id
        WHERE s.store_id=r.store_id AND s.route_id=r.id
          AND (s.status IN ('assigned','in_progress','occurrence')
            OR (s.status='delivered'
              AND s.delivered_at >= (((now() AT TIME ZONE 'America/Sao_Paulo')::date::timestamp AT TIME ZONE 'America/Sao_Paulo'))
              AND s.delivered_at < (((now() AT TIME ZONE 'America/Sao_Paulo')::date+1)::timestamp AT TIME ZONE 'America/Sao_Paulo')))
      ),'[]'::jsonb)
    ) ORDER BY r.assigned_at DESC
  ),'[]'::jsonb)
  INTO v_result
  FROM public.vortex_delivery_routes r
  WHERE r.store_id=p_store_id AND r.courier_user_id=auth.uid()
    AND (r.status IN ('assigned','in_route') OR r.assigned_at>now()-interval '30 days');

  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.rpc_get_delivery_dispatch_routes(p_store_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $function$
DECLARE
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.vortex_user_has_permission(p_store_id,'delivery.dispatch_view') THEN
    RAISE EXCEPTION 'Seu perfil não pode visualizar a central de rotas.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.vortex_store_members
    WHERE store_id=p_store_id AND user_id=auth.uid() AND status='active'
  ) THEN
    RAISE EXCEPTION 'Acesso ao estabelecimento não autorizado.';
  END IF;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id',r.id,'status',r.status,'route_version',r.route_version,
      'courier_user_id',r.courier_user_id,
      'courier_name',COALESCE(NULLIF(cm.display_name,''),NULLIF(u.raw_user_meta_data->>'display_name',''),'Motoboy'),
      'assigned_at',r.assigned_at,'started_at',r.started_at,
      'completed_at',r.completed_at,'cancelled_at',r.cancelled_at,
      'presence_status',COALESCE(cp.status,'unavailable'),
      'presence_updated_at',cp.updated_at,
      'stop_count',COALESCE(stats.stop_count,0),
      'delivered_count',COALESCE(stats.delivered_count,0),
      'occurrence_count',COALESCE(stats.occurrence_count,0),
      'returned_count',COALESCE(stats.returned_count,0),
      'events',COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'event_type',recent.event_type,'created_at',recent.created_at,'details',recent.details
        ) ORDER BY recent.created_at DESC)
        FROM (
          SELECT e.event_type,e.created_at,e.details
          FROM public.vortex_delivery_route_events e
          WHERE e.store_id=r.store_id AND e.route_id=r.id
          ORDER BY e.created_at DESC LIMIT 10
        ) recent
      ),'[]'::jsonb),
      'stops',COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'stop_id',s.id,'order_id',s.order_id,
          'sequence_number',s.sequence_number,'status',s.status,
          'occurrence_type',s.occurrence_type,'occurrence_notes',s.occurrence_notes,
          'occurrence_at',s.occurrence_at,'promised_delivery_at',s.promised_delivery_at,
          'started_at',s.started_at,'delivered_at',s.delivered_at,
          'distance_km',s.distance_km,
          'courier_payment_amount',s.courier_payment_amount,
          'courier_payment_rule_label',s.courier_payment_rule_label,
          'delivered_by_user_id',s.delivered_by_user_id,
          'display_id',o."displayId",
          'customer_name',regexp_replace(COALESCE(o.client,''),' \\([^()]*\\)$',''),
          'address',o.address,
          'destination_longitude',s.destination_longitude,
          'destination_latitude',s.destination_latitude,
          'location_precision',s.location_precision,
          'location_source',s.location_source,
          'payment_method',o.payment,
          'payment_status',o.payment_status,
          'amount_due',o.total,
          'cash_given',o.cashgiven,
          'change',o.change,
          'order_status',o.status
        ) ORDER BY s.sequence_number)
        FROM public.vortex_delivery_route_stops s
        LEFT JOIN public.vortex_kds_orders o
          ON o.store_id=s.store_id AND o.id=s.order_id
        WHERE s.store_id=r.store_id AND s.route_id=r.id
      ),'[]'::jsonb)
    ) ORDER BY CASE r.status WHEN 'in_route' THEN 0 WHEN 'assigned' THEN 1 ELSE 2 END,
      r.assigned_at DESC
  ),'[]'::jsonb)
  INTO v_result
  FROM public.vortex_delivery_routes r
  JOIN auth.users u ON u.id=r.courier_user_id
  LEFT JOIN public.vortex_store_members cm ON cm.store_id=r.store_id AND cm.user_id=r.courier_user_id
  LEFT JOIN public.vortex_delivery_courier_presence cp
    ON cp.store_id=r.store_id AND cp.courier_user_id=r.courier_user_id
  LEFT JOIN LATERAL (
    SELECT count(*) FILTER (WHERE s.status<>'cancelled')::integer AS stop_count,
      count(*) FILTER (WHERE s.status='delivered')::integer AS delivered_count,
      count(*) FILTER (WHERE s.status='occurrence')::integer AS occurrence_count,
      count(*) FILTER (WHERE s.status='returned')::integer AS returned_count
    FROM public.vortex_delivery_route_stops s
    WHERE s.store_id=r.store_id AND s.route_id=r.id
  ) stats ON true
  WHERE r.store_id=p_store_id
    AND (r.status IN ('assigned','in_route') OR r.assigned_at>now()-interval '30 days');

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_get_my_delivery_routes(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.rpc_get_delivery_dispatch_routes(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_get_my_delivery_routes(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_get_delivery_dispatch_routes(uuid) TO authenticated;

COMMIT;
