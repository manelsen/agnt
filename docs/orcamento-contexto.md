# Orçamento de contexto por turno

Antes desta mudança havia teto por tool (32 KiB) e **nenhum** teto para a soma
de um turno. Um turno pode ter até `MAX_TOOL_ITERATIONS = 12` rounds de
`MAX_PARALLEL_TOOLS = 4` tools, e `trim_history` só roda **uma vez por mensagem
do usuário** — durante o turno nada podava. O histórico crescia até
12 × 4 × 32 KiB = 1,5 MiB (≈384k tokens) antes de qualquer corte.

## O que foi medido, numa execução real

24 comandos `head -c 32768` pedidos no mesmo turno, pelo `run_tool_calls`:

| | Antes | Depois |
|---|---|---|
| Bytes que entrariam no histórico | **786.432** (768 KiB) | **271.488** (265 KiB) |
| Chamadas cortadas | 0 | 16 de 24 |
| Tokens aproximados (÷4) | ~192k | ~66k |

O primeiro corte pelo turno acontece na **9ª chamada** (bytes 585, saída real
`584` bytes + marcador) — exatamente o previsto: as 8 primeiras cabem inteiras
(8 × 32 KiB = 256 KiB = `MAX_TURN_OUTPUT`).

## Como funciona

`MAX_TURN_OUTPUT = 8 * MAX_TOOL_OUTPUT = 256 KiB`, e `Runner_State` carrega
`budget_left`, debitado em `run_one` sob `budget_lock` (tools de recursos
diferentes rodam em paralelo e todas debitam da mesma conta).

`budget_claim` decide nesta ordem:

1. **Teto da própria saída primeiro.** `per_tool = min(size, 32 KiB)`. Se isso
   cabe no saldo, devolve `per_tool` e o marcador é o de sempre: `[saída
   truncada: N bytes no total…]`.
2. **Só então o turno.** Se `per_tool` não cabe no saldo, o limite vira o que
   resta (com piso `MIN_TOOL_OUTPUT = 512` para não devolver nada) e o marcador
   passa a ser `[orçamento de saída do turno esgotado: N bytes restantes de
   262144]`.

A distinção entre os dois marcadores é o ponto do desenho: o modelo que vê
"saída truncada" tenta de novo com um filtro melhor; ver "orçamento do turno"
avisa que insistir não traz o resto naquele turno.

Uma tool sozinha continua com os 32 KiB inteiros — o orçamento é para o turno
acumulado, não para punir o caso comum.

## Bug de posse de memória encontrado no caminho

O primeiro teste do orçamento acusou `bad free`. A causa não era o orçamento:
**as threads de trabalho de `run_tool_calls` não herdam o `context.allocator` do
fio que chamou**. A saída de uma tool era alocada no heap do fio de trabalho e
liberada pelo alocador do fio principal.

Em produção os dois apontam para o mesmo heap, então o erro nunca apareceu —
`odin test` com tracking allocator é que expõe. Era latente desde antes desta
rodada (o `fake_exec` do teste antigo devolvia literal e escondia o caso).
Correção: `Runner_State.allocator = context.allocator` no `run_tool_calls` e
`context.allocator = state.allocator` no topo do `worker`.

## Testes

Quatro novos em `tests/tool_runner_test.odin`:

| Teste | O que garante |
|---|---|
| `test_orcamento_do_turno_corta_a_soma` | 24 × 32 KiB somam ≤ orçamento + marcadores, e nada virou falha |
| `test_orcamento_do_turno_marca_origem_do_corte` | o marcador de orçamento aparece e o de tamanho não é usado à toa |
| `test_orcamento_nao_afeta_chamada_unica` | uma tool sozinha recebe os 32 KiB inteiros, sem corte |
| `test_orcamento_e_debito_concorrente_correto` | 16 chamadas concorrentes respeitam o saldo (prova o lock) |

Suíte completa: **108 testes, 0 falhas, 0 `bad free`**.

## O que segue em aberto

- O orçamento limita o turno, não a conversa: 40 mensagens × 32 KiB ainda são
  1,25 MiB de histórico entre podas.
- Sem deadline por turno: 12 rounds × 60 s por comando ainda dão ~12 min de
  turno vivo (medido: `MAX_TOOL_ITERATIONS × Shell_Timeout`).
- Ordem de `docs/DEPLOY.md` preservada: deadline por turno → SIGTERM limpo →
  detecção de `bwrap` com aviso.
