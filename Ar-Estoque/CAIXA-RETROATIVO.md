# Caixa: sessão contínua

A sessão permanece aberta durante quantos dias forem necessários. Só o botão Fechar caixa encerra a sessão. O índice existente mantém um único caixa físico aberto por vez; sessões fechadas na mesma data são permitidas.

Cada movimento possui movement_date independente da abertura, com limite máximo no dia atual de Brasília. Datas anteriores, inclusive anteriores à abertura, são permitidas. created_at permanece o horário real do registro, sem reescrita. Pagamentos e estornos continuam usando o caixa aberto, com vínculos e idempotência existentes.

A abertura recebe data/hora em Brasília e saldo inicial. opened_at registra a abertura informada (que pode ser retroativa); os registros históricos existentes não são reescritos. closed_at registra a hora real do fechamento. O fechamento preserva saldo, entradas/saídas, valor contado, diferença e responsável, com a regra existente de justificativa para diferenças.

A tela mostra abertura, tempo aberto, última movimentação e todas as datas operacionais da sessão. O horário é o registro real; seu detalhe disponibiliza a data/hora completa. O histórico identifica a sessão pelo ID, mostra abertura, fechamento e duração, e pagina por opened_at + ID, sem perder sessões na mesma data.

## Migration

Aplicar 20261006120000_continuous_cash_sessions.sql depois das migrations anteriores e antes de disponibilizar a interface. Não aplicada ao Supabase remoto nesta tarefa.

- Remove UNIQUE de register_date, mantendo esse campo para compatibilidade como data de abertura.
- Substitui open_cash_register(date,numeric), retirando a restrição de uma sessão por data.
- Substitui as duas assinaturas de record_cash_movement, permitindo datas independentes e mantendo idempotência.
- Cria open_cash_session(timestamptz,numeric) para abertura com data/hora.
- Cria cash_session_history(integer,uuid) com cursor por sessão.
- Preserva close_cash_register, register_payment, reverse_payment, RLS, permissões e histórico.

Os testes usam PostgreSQL efêmero/PGlite, sem acessar dados de produção. Cobrem datas distintas na mesma sessão, saldo de R$ 250 para +100/+200/-50, retroatividade, timestamps preservados, pagamentos/estornos idempotentes, fechamento e novas sessões na mesma data.
