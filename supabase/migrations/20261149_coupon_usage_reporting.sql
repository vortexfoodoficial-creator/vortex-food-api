-- VORTEX FOOD
-- Leitura dos resgates reais de cupons pelo painel administrativo.
-- Os contadores são derivados do ledger protegido, nunca do JSON editável do cupom.
-- NÃO executar até receber a confirmação de que o pacote de migrações está pronto.

BEGIN;

CREATE OR REPLACE FUNCTION public.rpc_get_coupon_usage(p_store_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $function$
DECLARE
  v_usage jsonb;
BEGIN
  IF auth.uid() IS NULL OR p_store_id IS NULL
     OR NOT public.vortex_user_has_store_access(p_store_id)
     OR NOT public.vortex_user_has_permission(p_store_id, 'coupons.manage') THEN
    RAISE EXCEPTION 'Acesso não autorizado para consultar os resgates de cupons.';
  END IF;

  SELECT COALESCE(jsonb_object_agg(usage.discount_id, usage.total_uses), '{}'::jsonb)
  INTO v_usage
  FROM (
    SELECT discount_id, count(*)::integer AS total_uses
    FROM public.vortex_discount_redemptions
    WHERE store_id = p_store_id
      AND discount_kind = 'coupon'
      AND reversed_at IS NULL
    GROUP BY discount_id
  ) AS usage;

  RETURN v_usage;
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_get_coupon_usage(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_get_coupon_usage(uuid) TO authenticated;

COMMIT;
