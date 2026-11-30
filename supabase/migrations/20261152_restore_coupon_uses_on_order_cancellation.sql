-- VORTEX FOOD
-- Preserva o histórico de resgates, mas devolve a utilização disponível
-- quando a venda é cancelada/revertida.
-- NÃO executar até receber a confirmação de que o pacote de migrações está pronto.

BEGIN;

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
      AND reversed_at IS NULL;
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
