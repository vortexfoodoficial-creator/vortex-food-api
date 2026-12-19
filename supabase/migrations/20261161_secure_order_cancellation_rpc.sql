-- VORTEX FUSION: aplica permissões no servidor ao cancelamento integral de pedidos.
-- Também evita o retorno antecipado que podia deixar KDS e histórico em estados diferentes.
BEGIN;

CREATE OR REPLACE FUNCTION public.rpc_cancel_order(
  p_order_id text,
  p_reason text DEFAULT 'Cancelado via Sistema'::text
)
RETURNS json
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public, auth
AS $function$
DECLARE
  v_store_id uuid;
  v_membership_count integer;
  v_current_status text;
  v_order_status text;
  v_order_origin text;
  v_has_sale boolean := false;
  v_has_order boolean := false;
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

  -- Bloqueia primeiro o KDS e depois a venda, na mesma ordem da RPC de
  -- cancelamento de item, para reduzir concorrência e manter os dois registros.
  SELECT origin,status
    INTO v_order_origin,v_order_status
  FROM public.vortex_kds_orders
  WHERE store_id=v_store_id AND id=p_order_id
  FOR UPDATE;
  v_has_order := FOUND;

  SELECT status
    INTO v_current_status
  FROM public.vortex_sales_history
  WHERE store_id=v_store_id AND id=p_order_id
  FOR UPDATE;
  v_has_sale := FOUND;

  IF NOT v_has_order AND NOT v_has_sale THEN
    RETURN json_build_object('success',false,'message','Pedido não encontrado nesta loja.');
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

  IF v_has_sale AND v_current_status IS DISTINCT FROM 'cancelled' THEN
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
        updated_at=timezone('utc',now())
    WHERE store_id=v_store_id AND id=p_order_id;
    v_updated := v_updated OR FOUND;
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
