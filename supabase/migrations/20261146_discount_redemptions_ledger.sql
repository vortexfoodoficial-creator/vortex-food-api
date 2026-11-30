-- VORTEX FUSION
-- Ledger central e idempotente de cupons e promoções aplicados aos pedidos.
-- Esta migration cria somente a estrutura. O consumo será gravado pelas RPCs
-- transacionais de criação de pedido, nunca diretamente pelo navegador.
-- NÃO executar antes de concluir e revisar a integração das RPCs.

BEGIN;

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

COMMIT;
