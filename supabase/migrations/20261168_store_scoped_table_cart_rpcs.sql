-- VORTEX FUSION: elimina a suposição de que o usuário pertence a uma única loja.
-- As RPCs de comanda recebem store_id explícito e validam acesso/permissão nesse tenant.
BEGIN;

CREATE OR REPLACE FUNCTION public.rpc_get_table_carts(p_store_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog,public,auth
AS $function$
DECLARE
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.vortex_user_has_store_access(p_store_id) THEN
    RAISE EXCEPTION 'Acesso ao estabelecimento não autorizado.';
  END IF;
  IF NOT (
    public.vortex_user_has_permission(p_store_id,'tables.view')
    OR public.vortex_user_has_permission(p_store_id,'tables.open')
    OR public.vortex_user_has_permission(p_store_id,'tables.close')
  ) THEN
    RAISE EXCEPTION 'Seu perfil não pode consultar comandas de mesa.';
  END IF;

  SELECT COALESCE(jsonb_object_agg(table_number::text,cart_data),'{}'::jsonb)
  INTO v_result
  FROM public.vortex_table_carts
  WHERE store_id=p_store_id;

  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.rpc_save_table_cart(
  p_store_id uuid,
  p_table_number integer,
  p_cart jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog,public,auth
AS $function$
BEGIN
  IF auth.uid() IS NULL OR NOT public.vortex_user_has_store_access(p_store_id) THEN
    RAISE EXCEPTION 'Acesso ao estabelecimento não autorizado.';
  END IF;
  IF p_table_number IS NULL OR p_table_number NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'Número de mesa inválido.';
  END IF;

  IF p_cart IS NULL THEN
    IF NOT public.vortex_user_has_permission(p_store_id,'tables.close') THEN
      RAISE EXCEPTION 'Seu perfil não pode liberar uma comanda.';
    END IF;
    DELETE FROM public.vortex_table_carts
    WHERE store_id=p_store_id AND table_number=p_table_number;
    RETURN jsonb_build_object('success',true,'deleted',true);
  END IF;

  IF jsonb_typeof(p_cart) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Dados da comanda inválidos.';
  END IF;
  IF NOT (
    public.vortex_user_has_permission(p_store_id,'tables.open')
    OR public.vortex_user_has_permission(p_store_id,'tables.close')
  ) THEN
    RAISE EXCEPTION 'Seu perfil não pode atualizar comandas.';
  END IF;

  INSERT INTO public.vortex_table_carts(store_id,table_number,cart_data,updated_at,updated_by)
  VALUES(p_store_id,p_table_number,p_cart,now(),auth.uid())
  ON CONFLICT(store_id,table_number) DO UPDATE
  SET cart_data=EXCLUDED.cart_data,updated_at=now(),updated_by=auth.uid();

  RETURN jsonb_build_object('success',true,'deleted',false);
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_get_table_carts() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.rpc_save_table_cart(integer,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.rpc_get_table_carts(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.rpc_save_table_cart(uuid,integer,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_get_table_carts(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_save_table_cart(uuid,integer,jsonb) TO authenticated;

COMMIT;
