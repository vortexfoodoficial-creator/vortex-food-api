# Auditoria e continuidade — feature/store-data-isolation

Última atualização: 2026-12-19 (revisão contínua)

## Regras de trabalho

- Trabalhar exclusivamente na branch `feature/store-data-isolation`.
- Não alterar `main`, não sincronizar/rebasear/mesclar com `main`, não abrir PR e não publicar/deployar sem autorização expressa.
- Não executar SQL no projeto Supabase: as migrações são preparadas no GitHub e o proprietário executa manualmente quando autorizado.
- Não afirmar que algo foi aplicado, implantado ou testado em produção sem evidência.
- Tratar KDS, Delivery, PDV, Histórico de Vendas, Financeiro, Estoque, Cupons/Promoções, Relatórios e Painel do Motoboy como fluxos interligados; mudanças devem ser auditadas ponta a ponta.

## Decisões de produto confirmadas

### Cancelamento após saída do entregador

- Sem rastreamento GPS para apurar remuneração.
- O proprietário/gestor autorizado decide manualmente o valor: zero, parcial ou integral/outro valor.
- O Vortex registra a decisão e não arbitra a relação comercial.
- Pedido cancelado não pode ser marcado como entrega concluída.
- Compensação positiva aparece separadamente no extrato do entregador; decisão de R$ 0,00 fica no histórico operacional e não cria dívida financeira.
- A parada cancelada não pode bloquear as demais entregas da rota.
- A compensação não pode ser duplicada para a mesma parada.

## Alterações já preparadas nesta rodada

1. `supabase/migrations/20261160_manual_delivery_cancellation_compensation.sql`
   - Adiciona tipo/data/notas ao ledger de pagamentos.
   - Cria RPC de decisão manual protegida por `delivery.dispatch_manage`.
   - Exige rota efetivamente iniciada e pedido já cancelado no KDS.
   - Encerra somente a parada cancelada, libera a atribuição no KDS e conclui a rota/libera disponibilidade somente quando não houver outras paradas ativas.
   - Registra evento auditável e cria lançamento financeiro somente quando o valor for maior que zero.
   - Inclui compensações no mesmo extrato já usado pelo financeiro dos motoboys.

2. `supabase.js`
   - Expõe a nova RPC por `window.VortexDelivery.registerCancellationCompensation`.
   - Passa explicitamente o `store_id` ao cancelar pedido, evitando depender de usuário associado a uma única loja.
   - Adiciona `dbSavePdvOrderAtomic`, reconciliação do cache local com a nuvem e repetição automática de gravações pendentes ao abrir PDV/Mesas/KDS ou recuperar conexão.

3. `modulo21-delivery.html`
   - Adiciona ação para o gestor registrar a decisão quando o pedido cancelado ainda estiver em uma parada de rota iniciada ou registrada como retorno.
   - Atualiza o extrato para diferenciar entrega concluída de compensação por cancelamento.
4. `modulo22-motoboy.html`
   - Exibe as compensações separadamente no histórico/financeiro do próprio entregador, inclusive quando não há entrega concluída no período.
5. `modulo3-pdv.html`, `modulo5-mesas.html` e `modulo7-8-kds-pedidos.html`
   - PDV usa gravação transacional única para venda + KDS.
   - PDV, Mesas e KDS retomam automaticamente gravações pendentes após abrir o módulo.
6. `modulo15-financeiro.html` e `modulo10-relatorios.html`
   - Continuam somando o mesmo ledger de remuneração, agora incluindo compensações; os rótulos deixam isso explícito.
7. `20261156_public_delivery_fee_quote_checkout.sql`
   - Corrigida uma dependência ausente: cria `vortex_sales_history.public_request_id` e índice único por loja.
   - Persiste a mesma chave de idempotência no histórico de vendas tanto no primeiro envio quanto no reenvio idempotente.
8. `20261158_fix_delivery_item_cancellation_financials.sql`
   - Quando todos os itens são concedidos (`waive`), o histórico de vendas também passa a receber `status='cancelled'`; itens mantidos como cobrados (`charge`) continuam preservados na venda.
9. `supabase/verification/20261160_manual_delivery_cancellation_compensation_checks.sql`
   - Adiciona verificações pós-implantação de colunas, índice de idempotência, permissões, RLS, SECURITY DEFINER e trigger de reversão de cupons/promoções.
10. `supabase/preflight_delivery_promotions.sql`
   - Atualiza o escopo da pré-verificação para cobrir também a migração 68; inclui definições de KDS, estoque, fechamento de Mesa, RPCs de documentos da loja e colunas de `vortex_store_documents`.
11. `supabase/migrations/20261161_secure_order_cancellation_rpc.sql`
   - Substitui a autorização baseada em associação a uma única loja por `p_store_id` explícito e valida `vortex_user_has_store_access` e permissões específicas no servidor.
   - Sincroniza KDS e histórico mesmo se apenas um deles já estava cancelado.
   - Antes da saída, cancela a parada e libera a rota/entregador quando apropriado; depois da saída, mantém a parada para decisão manual de compensação.
12. `supabase/verification/20261161_order_cancellation_security_checks.sql`
   - Confere assinatura com `store_id`, SECURITY DEFINER, validação de permissão e revogação da assinatura antiga.
13. `supabase/migrations/20261162_sync_kds_payment_aliases.sql`
   - Sincroniza `payment`, `paymethod` e `pay_method` e cria a RPC transacional `rpc_create_pdv_order_atomic`, que grava venda e KDS na mesma transação.
14. `supabase/verification/20261162_pdv_kds_atomic_checks.sql`
   - Verifica a RPC atômica, permissões e aliases de pagamento no KDS.
15. `supabase/migrations/20261163_enforce_stock_movement_idempotency.sql`
   - Garante índice único por loja/chave de idempotência; interrompe a migração se houver duplicidades, sem apagar dados.
16. `supabase/verification/20261163_stock_idempotency_checks.sql`
   - Verifica índice, RPC segura de consumo de estoque e permissões.
17. `supabase/migrations/20261164_stock_quantity_audit_integrity.sql`
   - Impede alterar saldo diretamente na edição e registra saldo inicial como movimento.
18. `supabase/verification/20261164_stock_quantity_audit_checks.sql`
   - Confere a regra de alteração de saldo, o movimento inicial e as permissões.
19. `supabase/migrations/20261165_revoke_legacy_stock_consumption_rpc.sql`
   - Revoga a RPC antiga que permitia baixar estoque sem a permissão específica; o frontend já usa a RPC segura.
20. `supabase/verification/20261165_legacy_stock_rpc_revocation_checks.sql`
   - Confirma que anon/authenticated não executam a RPC legada e que a RPC segura permanece disponível.
21. `supabase/migrations/20261166_atomic_table_close.sql`
   - Fecha venda, pedidos KDS, pagamento e carrinho em uma única transação.
22. `supabase/verification/20261166_atomic_table_close_checks.sql`
   - Verifica as relações e permissões do fechamento transacional.
23. `supabase/migrations/20261167_atomic_table_stock_consumption.sql`
   - Inclui consumo idempotente de estoque no fechamento e permite recuperar comandas finalizadas.
24. `supabase/verification/20261167_atomic_table_stock_checks.sql`
   - Verifica a baixa de estoque na transação de fechamento.
25. `supabase/migrations/20261168_store_scoped_table_cart_rpcs.sql`
   - Substitui RPCs de comanda que presumiam uma única loja por assinaturas com `store_id` explícito.
26. `supabase/verification/20261168_store_scoped_table_cart_checks.sql`
   - Confirma isolamento por loja e revogação das assinaturas antigas.
27. `supabase.js`
   - Isola caches locais de vendas, KDS, comandas, estoque, movimentações, fichas técnicas, catálogo, cupons, contas bancárias e configurações por estabelecimento.
   - Valida o estabelecimento em relação ao usuário autenticado; registros pendentes sem `store_id` são arquivados e não enviados para outro tenant.
   - Adiciona sincronização de contas bancárias por documento da loja.
28. `modulo3-pdv.html`, `modulo5-mesas.html`, `modulo7-8-kds-pedidos.html`, `modulo12-estoque.html`, `modulo15-financeiro.html`, `modulo10-relatorios.html`, `modulo21-delivery.html` e `modulo-cupons.html`
   - Resolvem o estabelecimento antes de renderizar dados locais, usam caches do tenant ativo e preservam a sincronização entre PDV, Mesas, KDS, Estoque, Delivery, Financeiro, Relatórios e Cupons.
   - Mesas recupera gravações pendentes; PDV/KDS/Delivery deixam de misturar pedidos locais de outra loja.
29. `modulo15-financeiro.html`
   - Contas bancárias passam a carregar/salvar na nuvem por loja; alterações só são confirmadas na interface após retorno bem-sucedido da sincronização.


## Verificações feitas nesta rodada

- Branch confirmada: `feature/store-data-isolation`.
- HEAD da branch feature: verificar o SHA diretamente na branch `feature/store-data-isolation` após este commit de documentação.
- `main` permaneceu em `4e2226d75275813753b1d63063ff076f9c811b08`.
- Comparação GitHub após as alterações de implementação e antes deste commit documental: branch feature divergente, 1563 commits à frente e 3 atrás de main; este commit deve elevar o ahead para 1564. `main` continua em `4e2226d75275813753b1d63063ff076f9c811b08`. Não sincronizar sem autorização.
- Sintaxe JavaScript: `supabase.js`, `cliente-delivery.html`, `cliente-entrega.html`, `cliente-mesa.html`, `modulo3-pdv.html`, `modulo5-mesas.html`, `modulo7-8-kds-pedidos.html`, `modulo12-estoque.html`, `modulo-cupons.html`, `modulo21-delivery.html`, `modulo22-motoboy.html`, `modulo15-financeiro.html` e `modulo10-relatorios.html` passaram no parse estático após as últimas alterações.
- As 17 migrações pendentes (45, 47, 49, 50, 53, 56, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67 e 68) passaram na verificação lexical de aspas, delimitadores dollar-quote e parênteses; os 9 scripts de verificação (60–68) também passaram.
- Não há execução PostgreSQL disponível nesta auditoria; a migração ainda precisa de validação em ambiente Supabase de teste.
- Nenhuma migração foi aplicada; nenhuma Edge Function ou frontend foi implantado.
- Os caches locais pendentes de tenant desconhecido/divergente são arquivados, não reenviados automaticamente para outra loja. Isso evita mistura de dados; eventual recuperação deve ser feita no tenant de origem.
- O código atual pressupõe uma loja ativa por usuário/login (`maybeSingle()` na resolução de membership). Multi-loja por uma única conta exige seletor de loja e nova validação antes de ser habilitado.

## Migrações preparadas anteriormente — ordem de implantação pendente

1. `20261145_financial_and_discount_ledger.sql`
2. `20261147_manual_delivery_coupon_engine.sql`
3. `20261149_coupon_usage_reporting.sql`
4. `20261150_automatic_promotion_engine.sql`
5. `20261153_delivery_fee_quote_security.sql`
6. Implantar Edge Function `calculate-delivery-distance/index.ts` (gateway Verify JWT desativado conforme `supabase/config.toml`; a função faz validação interna).
7. `20261156_public_delivery_fee_quote_checkout.sql`
8. `20261158_fix_delivery_item_cancellation_financials.sql`
9. `20261160_manual_delivery_cancellation_compensation.sql` depois da 58.
10. `20261161_secure_order_cancellation_rpc.sql` depois da 60; atualiza o cancelamento integral com verificação de permissão e sincronização de paradas pré-despacho.
11. `20261162_sync_kds_payment_aliases.sql` depois da 61; sincroniza aliases de pagamento e cria a RPC transacional PDV+KDS.
12. `20261163_enforce_stock_movement_idempotency.sql` depois da 62; exige índice idempotente de estoque sem apagar duplicidades.
13. `20261164_stock_quantity_audit_integrity.sql` depois da 63; força toda alteração de saldo a gerar movimento auditável.
14. `20261165_revoke_legacy_stock_consumption_rpc.sql` depois da 64; revoga a RPC antiga de baixa sem permissão específica.
15. `20261166_atomic_table_close.sql` depois da 65; cria o fechamento transacional da comanda.
16. `20261167_atomic_table_stock_consumption.sql` depois da 66; inclui a baixa de estoque na transação e permite recuperação de comandas finalizadas.
17. `20261168_store_scoped_table_cart_rpcs.sql` depois da 67; passa store_id explícito nas RPCs de comanda.
18. Implantar os frontends/JS revisados somente depois das migrações 60 a 68.
19. `20261159_enforce_delivery_fee_quote.sql` por último, depois que a Edge Function e o frontend de checkout público estiverem publicados; esta continua sendo a migração final de enforcement.
20. Executar as verificações `20261160_manual_delivery_cancellation_compensation_checks.sql`, `20261161_order_cancellation_security_checks.sql`, `20261162_pdv_kds_atomic_checks.sql`, `20261163_stock_idempotency_checks.sql`, `20261164_stock_quantity_audit_checks.sql`, `20261165_legacy_stock_rpc_revocation_checks.sql`, `20261166_atomic_table_close_checks.sql`, `20261167_atomic_table_stock_checks.sql` e `20261168_store_scoped_table_cart_checks.sql` após as respectivas migrações.

A sequência final deve ser revalidada como um pacote antes de qualquer implantação. Não executar parcialmente em produção.

## Auditoria de sincronização — contrato de dados a verificar

| Fluxo | Fonte/registro canônico | Consumidores que precisam refletir a mudança |
|---|---|---|
| Pedido público de delivery | KDS + sales_history, vinculados por store_id/order_id/public_request_id | Cliente, KDS, Delivery, Financeiro, Cupons/Promoções, Relatórios |
| Pedido manual de delivery | RPC transacional de pedido + quote | KDS, sales_history, rota, Financeiro, cupons/promoções |
| Itens cancelados | rpc_cancel_kds_item + order_item_events | KDS, sales_history, estoque, carrinho de mesa quando aplicável, descontos |
| Rota/parada | vortex_delivery_routes / vortex_delivery_route_stops | Central Delivery, Painel do Motoboy, KDS (atribuição), histórico |
| Entrega concluída | stop delivered + snapshots + courier ledger | KDS, histórico, extrato do motoboy, Financeiro/Relatórios |
| Cancelamento após saída | stop cancelled + route event + ledger opcional | KDS, Delivery, Painel do Motoboy, extrato do entregador, histórico |
| Cupons/promoções | redemption ledger | Checkout, sales_history, KDS, relatórios de uso, cancelamentos/estornos |

## Pontos de auditoria ainda abertos

- [ ] Validar a migração 60 em PostgreSQL/Supabase de teste, inclusive permissões, concorrência, duplicidade e fechamento de rota.
- [x] Confirmado: a consulta da central de rotas retorna `order_status`, e a UI exibe a ação somente quando a rota já saiu e o pedido está cancelado.
- [ ] Conferir o comportamento se a rota for transferida antes da decisão de compensação: garantir que o motoboy correto receba o lançamento.
- [x] Corrigida a sincronização do cancelamento integral entre KDS e sales_history, distinguindo itens cobrados (`charge`) de itens concedidos (`waive`); ainda falta teste transacional real.
- [ ] Conferir estoque, eventos de item, descontos e redemptions após cancelamento parcial/integral.
- [ ] Validar o fluxo completo de checkout público: orçamento de entrega, hash/expiração/uso único, RPC, KDS, sales_history e ledger de desconto.
- [ ] Validar o fluxo manual de delivery e a integração do quote com a RPC.
- [x] Regra de compensação pós-saída confirmada como manual: sem GPS; gestor informa R$ 0, parcial, integral ou outro valor, com lançamento separado e idempotente.
- [x] Preparada gravação transacional PDV+KDS e fechamento transacional de Mesa com venda, KDS, pagamento, estoque e liberação da comanda; adicionada recuperação de pendências e escopo local por loja. Falta teste integrado real.
- [x] Preparado escopo de cache local por loja para vendas, KDS, comandas, estoque, catálogo, receitas, cupons, configurações e contas bancárias; falta validar com troca real de usuário/loja e modo offline.
- [ ] Validar Financeiro/DRE/caixa/relatórios em teste real; contas bancárias agora sincronizam por documento da loja e lançamentos financeiros usam cache identificado por tenant.
- [ ] Revisar isolamento, RLS, SECURITY DEFINER, grants e permissões em todas as RPCs novas/alteradas. A tabela de comandas agora usa `store_id` explícito e as caches locais são filtradas; falta revisar no preflight as definições reais de `rpc_get_kds_orders`, `rpc_cancel_kds_item`, `rpc_update_kds_order_status`, `rpc_get_store_document` e `rpc_save_store_document`, incluindo se aceitam a chave `financial_bank_accounts`. O modelo atual continua sendo uma loja ativa por login.
- [ ] Rodar testes de integração para idempotência, concorrência, rollback e sincronização entre módulos.
- [ ] Avaliar controle de concorrência otimista para alterações simultâneas da mesma comanda em dois dispositivos; o fechamento valida snapshot e pedidos KDS, mas o salvamento geral do carrinho ainda usa upsert.
- [ ] Fazer checklist de implantação, com backups e verificações antes/depois, somente quando autorizado.

## Limitações de validação conhecidas

- O repositório não tem suíte de testes automatizados identificada nas auditorias anteriores.
- Não foi possível executar PostgreSQL, testes reais de RPC, Supabase Edge Functions ou navegador integrado nesta rodada.
- Parse estático de JavaScript não comprova comportamento de runtime.
- A verificação lexical foi repetida nas 17 migrações pendentes (45, 47, 49, 50, 53, 56, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67 e 68): todas têm um BEGIN/COMMIT, aspas/delimitadores balanceados e parênteses fechados; os 9 scripts de verificação também passaram.
- As migrações 45–68 listadas acima e as alterações de frontend ainda não estão implantadas.
