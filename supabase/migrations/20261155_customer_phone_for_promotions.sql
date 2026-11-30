-- VORTEX FOOD
-- Armazena telefone normalizado da venda para regras de primeira compra e fidelidade.
-- Dados históricos sem telefone permanecem inalterados; novas vendas passam a registrar o dado.

BEGIN;

ALTER TABLE public.vortex_sales_history
  ADD COLUMN IF NOT EXISTS customer_phone text;

COMMENT ON COLUMN public.vortex_sales_history.customer_phone IS
  'Telefone normalizado do cliente, usado para identificar compras anteriores sem depender do nome cadastrado.';

COMMIT;
