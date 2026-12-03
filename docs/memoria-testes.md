# Memória: o que o `odin test` acusava e o que sobrou

Documento de medição. Tudo abaixo foi **executado** com a toolchain de
`docs/toolchain-odin.md`. Data: 2026-11-28.

## O ponto de partida

O `odin test` tem leak detector próprio: todo teste que aloca sem liberar
imprime `WARN` e lista as alocações. Antes desta rodada, com 97 testes:

```
35 testes com WARN
~700 linhas de "leak"/"bad free"
24 de "bad free" — a categoria que corrompe o heap
```

Esses avisos existiam desde antes, mas **ninguém conseguia vê-los**: sem
compilador, a suíte não rodava.

## O resultado

```
97 testes, todos passando
0 "bad free"
71 linhas de "leak"  (93 KB, sendo 32 KB de um único caso)
17 testes com WARN (eram 35)
```

Nenhuma asserção foi alterada. O comportamento observável é o mesmo — o que
mudou é que agora cada peça libera o que alocou.

## Os `bad free` — memória que não era do heap

Todos tinham a mesma raiz: alguém chamava `delete` em memória que **outro
alocador** (ou nenhum) controlava.

| onde | o que era | correção |
|---|---|---|
| `mcp/http.odin:114` | `delete(raw.body)` **depois** de um `defer http_response_destroy(&raw)` que já libera o corpo | remover o `delete` |
| `mcp/client.odin:236` | `dead_reason` alocado na **thread leitora** e liberado na principal — no runtime do Odin cada thread tem o seu heap | não alocar: os dois chamadores passam literal |
| `tools/workspace.odin:217` | `fmt.tprintf(...)` devolvido como `error`; `tprintf` usa o TEMP allocator e o chamador faz `delete` | `fmt.aprintf` |
| `mcp/oauth_flow.odin:297` | idem no `auth_url` | `aprintf` + liberar o `form_urlencode` |
| `workspace_test.odin` | `free(tool.data)` em 5 tools que **compartilham o mesmo** `data` | liberar uma vez |
| `workspace_test.odin` | `delete(reason)` em literal devolvido por `workspace_resolve` | não liberar |
| `tool_runner_test.odin` | `delete(s.seen)`/`delete(o.result.output)` em strings literais do fake | só o array é do teste |

O caso da thread é o mais instrutivo: o `strings.clone` estava "certo" na
leitura, e o `delete` também. O erro é que eles acontecem em threads
diferentes. Nenhuma revisão de código pega isso por inspeção; o detector pega,
porque ele sabe qual heap recebeu a alocação.

## Os vazamentos corrigidos

| arquivo | onde | quanto |
|---|---|---|
| `mcp/http.odin` | `to_lower` do nome de cada header nunca liberado ao sobrescrever a chave | 47 × 14 B |
| `mcp/oauth.odin` | `percent_encode` no `form_urlencode` | ~20 alocações por fluxo |
| `http_url.odin` | `port_to_string` no header `Host` | 5 B por requisição |
| `mcp/oauth_flow.odin` | chaves/valores das entradas do `json.Object` | 34–44 B por campo |
| `tests/http_client_test.odin` | só `delete(resp.body)`; headers e `Location` ficavam | 256 B por resposta |

## O que sobrou, e por quê

| origem | bytes | situação |
|---|---|---|
| `tool_runner.odin:48` `truncate_tool_output` | 32 KB | 1 caso: o teste injeta 1 MB e o truncamento devolve fatia; liberar exige mudar a assinatura |
| `oauth.odin:463` `wait_for_callback` | 4 KB | buffer do listener de callback; o teste aborta antes do fim |
| `base64`/`builder` do OAuth | 44–64 B | caminho de token; alocação por chamada |
| `unmarshal` do json | 4–17 B | campos que o chamador não pediu |
| `url_resolve` | 13–27 B | resolução de `Location` relativo |

**Dos 93 KB restantes, 32 KB são um único caso de teste.** O resto são
dezenas de alocações pequenas no caminho de OAuth/JSON, que somam menos de
1 KB por execução. Não há vazamento que cresça com o tempo de execução do
agente: cada um é uma alocação fixa por chamada.

## Reproduzir

```sh
export ODIN_ROOT=$HOME/.local/odin-toolchain/odin
export PATH=$ODIN_ROOT:$HOME/.local/odin-toolchain/bin:$PATH
odin test tests
odin test tests -define:ODIN_TEST_NAMES=tests.test_http_get_simples   # um teste só
```

O leak detector é ligado por padrão no `odin test`; `-define:ODIN_TEST_MEMORY=false`
desliga.

## Rodada 006: ownership explícito

A medição acima é histórica (97 testes). O RFC 006 substitui a estratégia de
correção pontual por um contrato de ownership e um gate próprio.

Fundação já verificada:

- `tests/ownership_test.odin` cobre `Args`, `tool_result_destroy`,
  `strings_slice_destroy`, `Memory_Entries`, `Relation_List`, guardas de banco
  nulo e o alocador de `memory_db_dump`: 9 testes, zero alocações pendentes.
- `memory_db_recall`/`trace` devolvem wrappers com dono; agente e tools de
  memória usam `memory_entries_destroy`/`relations_destroy`.
- Gate em `scripts/check-memory.sh`: `odin check src -vet -strict-style`,
  suíte normal com leak detector e recorte ASan dos testes de ownership.

## Resultado final (2026-12-02)

- Suíte completa: **253 testes verdes**.
- Gate `scripts/check-memory.sh`: `odin check src -vet -strict-style`, suíte
  normal e **25 testes de ownership sob ASan**, todos verdes.
- O leak detector ainda imprime WARN em três testes:
  - `test_message_allocated_in_main_freed_in_thread_is_bad_free`: intencional,
    documenta o defeito de alocador entre threads;
  - `test_oauth_client_preregistrado_sem_dcr`: 4 buffers de 70 B + 32 B da chave
    do cofre em cache global;
  - `test_oauth_fluxo_completo_e_refresh`: 2 buffers de 66 B.
  Os buffers de OAuth são limitados por autorização (não por turno) e não há
  `bad free`; a chave do cofre é cache de processo. O gate ASan não os inclui.
- R3: `test_agent_loop_recicla_temp_allocator_por_turno` roda 200 turnos e
  `test_tool_runner_1000_calls_sem_vazamento` roda 1000 chamadas de tool, ambos
  sem alocação pendente.

Comandos:

```sh
./scripts/check-memory.sh
odin test tests
odin test tests -define:ODIN_TEST_NAMES=tests.test_http_redirect_absoluto_sem_uaf
```
