-- VORTEX FUSION: alterações cadastrais não podem mudar saldo sem movimento auditável.
-- Quantidade inicial de item novo gera movimento de entrada na mesma transação.
BEGIN;

CREATE OR REPLACE FUNCTION public.rpc_save_stock_items(p_store_id uuid,p_items jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $function$
DECLARE
  v_item jsonb;
  v_id text;
  v_existing public.vortex_stock_items%ROWTYPE;
  v_name text;
  v_category text;
  v_unit text;
  v_qty numeric;
  v_cost numeric;
  v_min_stock numeric;
  v_barcode text;
  v_movement_key text;
  v_manage boolean;
  v_adjust boolean;
  v_cost_access boolean;
  v_count integer := 0;
BEGIN
  IF auth.uid() IS NULL OR NOT public.vortex_user_has_store_access(p_store_id) THEN
    RAISE EXCEPTION 'Acesso não autorizado.';
  END IF;
  v_manage := public.vortex_user_has_permission(p_store_id,'stock.manage_items');
  v_adjust := public.vortex_user_has_permission(p_store_id,'stock.adjust');
  v_cost_access := public.vortex_user_has_permission(p_store_id,'stock.view_costs');

  IF jsonb_typeof(COALESCE(p_items,'[]'::jsonb)) IS DISTINCT FROM 'array'
     OR jsonb_array_length(COALESCE(p_items,'[]'::jsonb))>1000 THEN
    RAISE EXCEPTION 'Lista de itens inválida.';
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(COALESCE(p_items,'[]'::jsonb))
  LOOP
    v_id := NULLIF(BTRIM(v_item->>'id'),'');
    IF v_id IS NULL THEN RAISE EXCEPTION 'Item sem identificador.'; END IF;

    SELECT * INTO v_existing
    FROM public.vortex_stock_items
    WHERE store_id=p_store_id AND id=v_id
    FOR UPDATE;

    v_name := left(COALESCE(v_item->>'name',''),160);
    v_category := left(COALESCE(v_item->>'category','Geral'),100);
    v_unit := left(COALESCE(v_item->>'unit','un'),30);
    v_qty := COALESCE(NULLIF(v_item->>'qty','')::numeric,0);
    v_cost := COALESCE(NULLIF(v_item->>'cost','')::numeric,0);
    IF NOT v_cost_access THEN v_cost := CASE WHEN FOUND THEN COALESCE(v_existing.cost,0) ELSE 0 END; END IF;
    v_min_stock := COALESCE(NULLIF(v_item->>'min_stock','')::numeric,0);
    v_barcode := left(COALESCE(v_item->>'barcode',''),80);

    IF v_name='' OR v_qty<0 OR v_cost<0 OR v_min_stock<0 THEN
      RAISE EXCEPTION 'Dados inválidos em um item do estoque.';
    END IF;

    IF NOT FOUND THEN
      IF NOT v_manage THEN RAISE EXCEPTION 'Seu perfil não pode cadastrar itens de estoque.'; END IF;
      IF v_qty>0 AND NOT v_adjust THEN RAISE EXCEPTION 'Seu perfil não pode definir quantidade inicial de estoque.'; END IF;
      IF v_cost>0 AND NOT v_cost_access THEN RAISE EXCEPTION 'Seu perfil não pode cadastrar custos de insumos.'; END IF;

      INSERT INTO public.vortex_stock_items(store_id,id,name,category,unit,qty,cost,min_stock,barcode,updated_at)
      VALUES(p_store_id,v_id,v_name,v_category,v_unit,
        CASE WHEN v_adjust THEN v_qty ELSE 0 END,
        CASE WHEN v_cost_access THEN v_cost ELSE 0 END,
        v_min_stock,v_barcode,now());

      -- Quantidade inicial também gera histórico; a transação garante que
      -- cadastro e movimento sejam confirmados juntos.
      IF v_adjust AND v_qty>0 THEN
        v_movement_key := left('stock_initial_'||replace(gen_random_uuid()::text,'-',''),180);
        INSERT INTO public.vortex_stock_movements(
          store_id,id,item_id,item_name,type,qty,reason,idempotency_key,created_at
        ) VALUES (
          p_store_id,
          'mov_'||replace(gen_random_uuid()::text,'-',''),
          v_id,
          v_name,
          'entry',
          v_qty,
          'Saldo inicial do cadastro do item',
          v_movement_key,
          now()
        );
      END IF;
    ELSE
      IF NOT v_manage AND NOT v_adjust THEN
        RAISE EXCEPTION 'Seu perfil não pode editar itens ou quantidades de estoque.';
      END IF;
      IF NOT v_manage AND (
        v_name IS DISTINCT FROM v_existing.name
        OR v_category IS DISTINCT FROM v_existing.category
        OR v_unit IS DISTINCT FROM v_existing.unit
        OR v_min_stock IS DISTINCT FROM v_existing.min_stock
        OR v_barcode IS DISTINCT FROM v_existing.barcode
      ) THEN
        RAISE EXCEPTION 'Seu perfil não pode alterar os dados cadastrais dos insumos.';
      END IF;
      IF v_qty IS DISTINCT FROM v_existing.qty THEN
        RAISE EXCEPTION 'Para alterar a quantidade, registre uma entrada ou saída no módulo de Estoque. A edição cadastral não altera saldo.';
      END IF;
      IF v_cost IS DISTINCT FROM v_existing.cost AND NOT v_cost_access THEN
        RAISE EXCEPTION 'Seu perfil não pode alterar custos de insumos.';
      END IF;

      UPDATE public.vortex_stock_items
      SET name=CASE WHEN v_manage THEN v_name ELSE name END,
          category=CASE WHEN v_manage THEN v_category ELSE category END,
          unit=CASE WHEN v_manage THEN v_unit ELSE unit END,
          cost=CASE WHEN v_cost_access THEN v_cost ELSE cost END,
          min_stock=CASE WHEN v_manage THEN v_min_stock ELSE min_stock END,
          barcode=CASE WHEN v_manage THEN v_barcode ELSE barcode END,
          updated_at=now()
      WHERE store_id=p_store_id AND id=v_id;
    END IF;

    v_count:=v_count+1;
  END LOOP;

  RETURN jsonb_build_object('success',true,'processed',v_count);
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_save_stock_items(uuid,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rpc_save_stock_items(uuid,jsonb) TO authenticated;

COMMIT;
