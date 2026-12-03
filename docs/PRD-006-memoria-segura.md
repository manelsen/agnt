# PRD: Segurança de memória: free inválido, uso após free e vazamentos

**Status:** implementado · **Versão:** 1.1 · **Data:** 2026-12-02
**Base:** `master @ 5c6240f` · **RFC:** `docs/RFC-006-memoria-segura.md`

---

## 1. Problema

O agente é um processo de longa duração. Ele fica semanas no ar, recebe
mensagens, chama tools, mantém conexões MCP e renova tokens OAuth. Nesse
modelo, um erro de memória não é um bug de sessão: é uma queda do processo ou
um crescimento de RSS que só aparece dias depois.

Uma varredura defensiva encontrou três falhas críticas reproduzidas com
AddressSanitizer e um conjunto de falhas altas e médias. As críticas estão em
caminhos normais de uso, não em casos exóticos:

| Falha | Caminho | Efeito |
|---|---|---|
| redirect HTTP com `Location` absoluto | qualquer API que redirecione | uso após free na URL seguinte; host errado ou SIGSEGV |
| ordem de `defer` em `delegate_task` | toda chamada de delegação | uso após free no array de tools; corrupção de heap |
| `vault.key` truncado ou corrompido | boot com chave inválida | double free; processo aborta antes de abrir o agente |

As falhas altas atingem o daemon em execução:

- `/memory` com SQLite indisponível faz `delete` em um literal.
- `memory_db_connect`, `trace` e `recall` desreferenciam `nil` quando a
  inicialização do banco falha e o processo continua.
- O transporte MCP stdio vaza a linha inteira de cada resposta e tem uma
  corrida entre timeout e entrega da resposta.
- Uma reconexão MCP libera o catálogo de tools que as tools em uso ainda
  referenciam.
- Duas tools MCP paralelas podem renovar e destruir o mesmo token OAuth.
- Toda tool vaza as strings alocadas por `json.unmarshal` dos argumentos.
  Em `write_file`, o vazamento inclui o conteúdo inteiro do arquivo.
- Resultados de `memory_db_recall` e `memory_db_trace` liberam o array e
  esquecem as strings de cada elemento.

O restante da varredura está no RFC, com arquivo, linha, evidência e correção.

## 2. Objetivos

1. **Eliminar as três falhas críticas** antes de qualquer outra mudança.
2. **Um contrato de ownership por valor.** Toda string ou estrutura composta
   tem um dono declarado e um procedimento de destruição. Nenhuma função
   devolve ora memória emprestada, ora memória alocada.
3. **Eliminar vazamentos que crescem com o tempo de execução.** Um turno, uma
   tool call ou um poll não pode deixar memória para trás.
4. **Tornar a concorrência explícita** em tokens OAuth, pendências MCP e fila
   da agenda. O alocador de memória que cruza threads fica registrado no dono.
5. **Colocar a verificação na toolchain**: `-vet`, `-strict-style`,
   AddressSanitizer e testes com `mem.Tracking_Allocator`.
6. **Não mudar o comportamento visível** do CLI, do Telegram ou do formato da
   sessão.

### Não-objetivos

- Coletor de lixo ou arena global para todas as tools.
- Reescrever o cliente HTTP, o runner de tools ou o transporte MCP.
- Ganho de desempenho. As mudanças podem custar uma cópia a mais em caminhos
  de erro.
- Novas features de agente, agenda ou memória.
- Trocar a linguagem ou a toolchain.

## 3. Requisitos

### R1: P0 sem free inválido nem uso após free

- Redirect absoluto: `url_resolve` devolve uma string própria e o chamador
  libera a URL anterior antes de trocar de hop.
- `delegate_task`: a destruição das tools de execução libera o `data`
  compartilhado e o array na ordem correta, sem depender da ordem dos `defer`
  no chamador.
- `vault.key` inválido: exatamente uma liberação no caminho de erro, com o
  mesmo alocador da leitura.

Aceite: os três casos rodam sob ASan sem erro. Cada caso tem teste dedicado.

### R2: Contrato único de ownership

- Função que aloca devolve memória do chamador. Função que empresta diz
  "emprestado" no comentário e nunca recebe `delete` do chamador.
- Estruturas que o chamador destrói guardam o `mem.Allocator` usado na
  alocação.
- Todo construtor `make_*` tem um `destroy_*` que libera os elementos, o
  `data` compartilhado e o array. O chamador não escolhe a ordem.
- `Tool_Result.output` e `Tool_Result.error` continuam exclusivos, alocados e
  de propriedade do chamador, com um `tool_result_destroy`.
- `Channel.send` empresta a mensagem. O chamador continua dono e destrói
  depois do envio.

Aceite: os helpers novos têm teste de ownership com tracking allocator e
`current_memory_allocated == 0` no fim.

### R3: Vazamentos em laço longo

- Argumentos de tools: `json.parse` com `defer json.destroy_value` ou um
  `*_destroy` pareado. Nenhuma string de argumento fica sem dono.
- MCP stdio: a linha de resposta é liberada depois do decode. O `Pending` não
  é liberado enquanto a leitora ainda pode escrever nele.
- Memória SQLite: `Memory_Entries` e a lista de relações têm destruição por
  elemento.
- Telegram, agenda, SSE e `process_exec`: todo retorno de erro libera o que o
  `unmarshal` ou o processo alocou.
- O laço da leitora da agenda recicla o `context.temp_allocator` a cada
  iteração.

Aceite: teste de 200 turnos e 1.000 tool calls com RSS estável. A diferença
entre o pico e o fim fica abaixo de 1 MB no harness de teste.

### R4: Concorrência explícita

- Tokens OAuth são lidos e escritos sob um `sync.Mutex`. O bearer devolvido é
  uma cópia do chamador.
- `Pending` MCP tem estado de entrega protegido por `pending_lock`. O waiter
  só libera o `Pending` depois que a leitora terminou de escrever e de
  sinalizar a entrega.
- A fila da agenda é liberada depois de parar e juntar a leitora.
- Buffers que cruzam threads usam alocador thread-safe registrado no dono
  (`runtime.heap_allocator()` em teste, heap padrão em produção).

Aceite: testes com resposta MCP atrasada, duas tools MCP concorrentes e
`schedule_channel_destroy` durante poll.

### R5: Verificação na toolchain

- `odin check src -vet -strict-style` passa sem diagnóstico.
- `odin test tests` passa com o leak detector ligado.
- Um script `scripts/check-memory.sh` roda o gate de ASan nos testes de
  ownership. O script falha em qualquer erro do sanitizer.
- Testes que cruzam threads usam `runtime.heap_allocator()` para as strings
  compartilhadas, porque o tracking allocator do `odin test` não é
  thread-safe.

Aceite: script verde localmente e em CI.

### R6: Compatibilidade

- O formato de `session.json`, o protocolo MCP e o comportamento do CLI ficam
  iguais.
- As assinaturas internas podem mudar, mas todos os chamadores são migrados
  no mesmo commit.
- Nenhuma mensagem de erro existente some sem substituto.

Aceite: suíte completa verde e o cenário de ponta a ponta com provider falso
produz a mesma saída.

## 4. Métricas de aceite

| Requisito | Prova |
|---|---|
| R1 | ASan sem erro em redirect absoluto, `delegate_task` e `vault.key` truncado |
| R1 | três testes novos, cada um falhando antes da correção |
| R2 | teste de ownership com `mem.Tracking_Allocator` e zero alocações no fim |
| R3 | RSS de 200 turnos e 1.000 tool calls com delta menor que 1 MB |
| R3 | `odin test tests` sem `bad free` e sem novos `WARN` nos testes tocados |
| R4 | teste MCP com resposta no limite do timeout e teste de dois refreshes concorrentes |
| R5 | `scripts/check-memory.sh` verde |
| R6 | suíte completa verde e saída do CLI inalterada |

## 5. Prioridade e ordem de entrega

Um commit por bloco. Cada commit compila, passa nos testes e adiciona o teste
da correção.

1. **P0, críticos.** Redirect absoluto, `delegate_task`, `vault.key`.
2. **P1, altos.** `/memory` com banco nulo, guardas de `memory_db`, MCP stdio,
   reconexão MCP, OAuth concorrente, argumentos de tools, resultados de
   memória.
3. **P2, médios.** Vazamentos do cliente HTTP, Telegram, web, agenda,
   notificações do agente, SSE e limpeza do MCP.
4. **P3, baixos.** `format_hhmm`, `memory_db_init`, `prlimit`, descoberta de
   modelos, `to_lower` do setup, `server_last_error`, documentação.

O P0 destrava o resto. O P1 é o que impede o daemon de crescer ou cair sem
interação. O P2 e o P3 podem ir em commits separados sem bloquear o deploy.


## 6. Resultado

Implementado em 2026-12-02. A suíte completa tem 253 testes verdes; o gate
`scripts/check-memory.sh` roda `odin check src -vet -strict-style`, a suíte
normal e 25 testes de ownership sob AddressSanitizer.

- R1: redirect absoluto, `delegate_task` e `vault.key` truncado passam sob ASan.
- R2: fundação e destrutores de tools com `mem.Tracking_Allocator` e zero ao fim.
- R3: 200 turnos de agente e 1000 chamadas de tool sem alocação pendente; o leak
  detector restante tem 3 WARN conhecidos (teste intencional de bad free entre
  threads, buffers de OAuth por autorização e a chave do cofre em cache global).
- R4: `Pending` MCP com publicação sob lock, OAuth com `oauth_lock` e agenda
  parando/juntando a leitora antes das filas.
- R5: `scripts/check-memory.sh` verde.
- R6: formato de `session.json`, protocolo MCP e comportamento do CLI preservados
  pela suíte completa.
