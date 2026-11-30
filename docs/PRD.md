# PRD — Robustez e contenção de dano do Agnt

**Status:** ativo · **Versão:** 1.0 · **Data:** 2026-11-29
**Base:** `master` @ `37c1d16` · **Escopo:** agente local em Odin (CLI + Telegram + MCP)

---

## 1. Problema

O Agnt já conversa com LLMs, executa tools, persiste memória em SQLite e fala MCP
(stdio, Streamable HTTP, OAuth 2.1). A varredura de código mostrou que a
**capacidade** está bem coberta — 64 testes verdes, ASan limpo nos caminhos
exercitados — mas as **fronteiras de confiança** não estão.

O agente hoje trata como confiável aquilo que não é: o que o modelo pede, o que
um servidor MCP devolve, o que um arquivo de configuração contém. Três dessas
fronteiras falham de forma comprovada.

### Evidência da varredura

| # | Achado | Severidade | Como foi comprovado |
|---|--------|-----------|---------------------|
| P0-1 | `read_file`/`write_file` escapam do workspace com `../` | **P0** | `read_file("../../../../../etc/hostname")` devolveu `e2b.local`; `write_file` criou `/tmp/par/ESCAPOU.txt` fora do workspace |
| P0-2 | Output de tool entra no histórico sem limite | **P0** | `read_file` sem teto; um arquivo de 40 MB vai inteiro para o contexto |
| P0-3 | Servidor MCP morto aborta o turno inteiro | P1 | `server_call_tool` → `mark_dead` → todas as tools falham; nenhuma reconexão |
| P1-1 | Nenhum retry no provider (429/5xx/timeout) | P1 | `classify_http_error` só formata a mensagem; um 429 transitório derruba o turno |
| P1-2 | Telegram: sem backoff e offset avança antes de processar | P1 | `telegram.odin:239` grava o offset **antes** de `if len(text) == 0`; falha no meio perde a mensagem; erro de rede vira `sleep` curto em loop |
| P1-3 | Loop de tool calls sem limite de iterações | P1 | `agent.odin:155` — `for {}` só sai por `break`; um modelo que insiste em chamar tool nunca encerra o turno |
| P1-4 | `REQUEST_TIMEOUT` de 120 s no stdio vs 60 s no HTTP | P2 | `client.odin:18`; servidor travado segura a thread por 2 min |
| P2-1 | 17 imports não usados (`odin build -vet`) | P2 | `odin build src -vet` lista 17 |
| P2-2 | `.env` corrompido aceito em silêncio | P2 | `load_env_file` ignora linha sem `=` sem avisar; config vira vazia e o erro só aparece depois |
| P2-3 | `save_tokens` do OAuth ignorado | P2 | `oauth_flow.odin:353` — `_ = save_tokens(...)`; refresh não sobrevive ao restart |

---

## 2. Objetivos

1. **Nenhuma tool lê ou escreve fora do workspace**, salvo caminho explicitamente
   autorizado na configuração.
2. **Nenhuma tool pode inflar o contexto** além de um teto conhecido.
3. **Falha de dependência externa não derruba o turno** — o agente tenta de novo
   quando é transitório e explica quando não é.
4. **O turno termina sempre**, inclusive com um modelo que entra em loop de tools.

### Não-objetivos (explícitos)

- Agnt como **servidor** MCP. Continua fora de escopo.
- Sandbox de sistema (seccomp, containers, cgroups) para `run_shell_command`.
  É o próximo passo de segurança, mas não cabe neste escopo: exige decidir sobre
  dependências de plataforma.
- Reescrita do transporte HTTP/OAuth, que acabou de entrar e está testado.

---

## 3. Requisitos

### R1 — Confinamento de caminho (P0)

- `read_file`, `write_file` e `list_files` resolvem o caminho e **rejeitam**
  qualquer resultado fora de `workspace_path`.
- A verificação é sobre o caminho **resolvido** (symlinks incluídos), não sobre
  a string de entrada.
- Erro devolvido ao modelo é acionável: diz o caminho pedido e que ele está fora
  do workspace — o modelo precisa poder se corrigir.
- Vale para caminho absoluto (`/etc/passwd`) e relativo (`../../etc/passwd`).

### R2 — Teto de saída de tool (P0)

- Toda saída de tool que entra no histórico é truncada em um limite configurável
  (padrão 32 KB) com marcador explícito de truncamento.
- O limite vale para `read_file`, `run_shell_command`, `run_python_script`,
  `web_fetch` e tools MCP — não só para as de web, que já têm `limit`.
- Truncar **não** é falhar: a tool devolve sucesso com o texto cortado e um aviso
  no fim, para o modelo saber que faltou conteúdo.

### R3 — Resiliência do provider (P1)

- Retry com backoff exponencial (base 1 s, jitter, teto 30 s) para 429, 5xx,
  erros de rede e timeout.
- Número de tentativas configurável (padrão 3).
- 401/403/400 **não** são retentados (não são transitórios) — erro na hora.
- Respeitar `Retry-After` quando o servidor mandar.

### R4 — Limite de iterações de tool no turno (P1)

- Um turno tem no máximo N ciclos de tool call (padrão 12).
- Ao estourar, o agente envia ao canal uma mensagem dizendo que parou por
  excesso de ciclos, em vez de girar para sempre.

### R5 — Servidor MCP morto não é fatal (P1)

- Falha de um servidor MCP afeta **apenas as tools daquele servidor**; as demais
  continuam funcionando.
- Motivo da morte aparece na mensagem da tool.
- `REQUEST_TIMEOUT` alinhado ao do HTTP (60 s).

### R6 — Higiene (P2)

- `odin build -vet` limpo (17 imports não usados removidos).
- `.env` com linha malformada emite aviso em stderr, sem abortar.
- `save_tokens` do OAuth reporta falha em vez de ser ignorado.
- Telegram grava o offset **depois** de processar a mensagem; erro de rede usa
  backoff exponencial.

---

## 4. Critérios de aceite

Cada item abaixo é verificável por teste automatizado ou por execução real
registrada. Nenhum item é aceito por inspeção visual.

| Req | Critério |
|-----|----------|
| R1 | Teste com `read_file("../../../../etc/passwd")` e `write_file` para fora: ambos rejeitados com erro; arquivo marcador fora do workspace **não** existe depois |
| R1 | Caminho com symlink apontando para fora é rejeitado |
| R2 | Tool devolvendo 1 MB chega ao histórico com ≤ 32 KB + marcador |
| R3 | Mock que devolve 429 duas vezes e 200 na terceira: turno conclui com sucesso, 3 tentativas registradas |
| R3 | Mock que devolve 401: **uma** tentativa, sem retry, erro claro |
| R4 | Mock que sempre pede tool: turno termina no limite com mensagem ao usuário |
| R5 | Dois servidores MCP, um morto: tools do vivo continuam respondendo |
| R6 | `odin build src -vet` sem saída de erro; `odin test tests` verde |

**Regressão:** a suíte atual (64 testes) precisa continuar verde em todos os
estágios. Nenhum estágio é considerado pronto sem `odin test tests` verde e ASan
limpo no caminho alterado.

---

## 5. Entrega em estágios

Cada estágio é independente o suficiente para virar um commit revisável.

| Estágio | Conteúdo | Risco | Por que nesta ordem |
|---------|----------|-------|---------------------|
| 1 | R1 + R2 (confinamento e teto) | baixo | Dano real hoje: o modelo pode ler `~/.ssh/id_rsa` e postar. É o mais barato de todos |
| 2 | R4 + R5 (limites de turno) | baixo | Falhas de disponibilidade com correção pequena |
| 3 | R3 (retry do provider) | médio | Mexe no caminho quente; precisa de mock com falhas programadas |
| 4 | R6 (higiene) | baixo | Pode entrar em qualquer momento; fica por último por ser cosmético |

Estágios 1 e 2 atacam o que é comprovadamente explorável. O estágio 3 melhora a
experiência sob rede ruim, mas não abre buraco novo se ficar para depois.

---

## 6. Riscos e decisões abertas

| Risco | Mitigação |
|-------|-----------|
| R1 quebrar uso legítimo de caminho absoluto (usuário pede "leia `/tmp/x`") | Decisão: por padrão só o workspace. Se o usuário quiser mais, `workspace_allow` explícito na config. Registrar a decisão no RFC |
| R2 truncar demais e o modelo não conseguir trabalhar | Limite configurável; aviso explícito no fim do texto para o modelo pedir outra leitura (por faixa) |
| R3 retry mascarar erro real (loop de 429 por quota) | Teto de tentativas + 401/403/400 nunca retentados |
| R4 limite baixo demais atrapalhar tarefa legítima de muitas tools | Padrão 12 ciclos, configurável |

**Ponto que exige decisão do usuário:** R3 retenta só erros transitórios, mas
`run_shell_command` continua sem sandbox. Um comando destrutivo pedido pelo
modelo roda. Isso está registrado como não-objetivo, mas precisa estar explícito
na documentação do produto — quem instala precisa saber.

---

## 7. Métricas de sucesso

- 0 caminhos de escrita fora do workspace em teste adversarial.
- Suíte de 64 → ~80 testes, todos verdes, ASan limpo.
- `odin build -vet` sem diagnóstico.
- Turno com modelo em loop termina em < 3 min com mensagem ao usuário.

---

## 8. Registro de execução

Varredura e implementação na branch `arena/fad40ab5-agnt`, base `37c1d16`.

| Req | Estado | Evidência |
|-----|--------|-----------|
| R1 confinamento | **feito** | `read_file("../../../../../etc/hostname")` → `Erro: caminho sai do workspace`; `write_file` para `/tmp/par/ESCAPOU.txt` → bloqueado, arquivo não criado. Symlink para `/etc` rejeitado; symlink interno aceito |
| R2 teto de saída | **feito** | tool devolvendo 1 MB chega ao runner com ≤ 32 KB + marcador; corte em code point UTF-8 testado |
| R3 retry do provider | **feito** | mock 429×2 + 200 → 3 chamadas, backoff 0,95 s e 2,45 s, turno concluído; 401 → 1 chamada, sem retry |
| R4 limite de turno | **feito** | mock que sempre pede tool → para em 12 ciclos com mensagem ao usuário (0,1 s) |
| R5 MCP morto isolado | **feito** | servidor que morre reconecta em 0,04 s; servidor morto não afeta o outro |
| R6 higiene | **feito** | `odin build src -vet` limpo (era 17 diagnósticos); `.env` malformado avisa; `save_tokens` reporta; offset do Telegram só avança após processar |

### Achados que a varredura produziu além do plano

1. **Double free no transporte stdio** (`server_request` liberava a linha que
   ainda pertencia ao `Pending`) — herdado da rodada anterior, exposto pela
   instrumentação de `odin test`.
2. **Suíte instável por corrida de ambiente**: testes OAuth paralelos
   compartilhavam `AGNT_OAUTH_*` e `AGNT_CONFIG_DIR` globais e a mesma porta de
   callback → **3 falhas em 10 execuções**, já no `master` antes destas mudanças.
   Corrigido com lock e portas dinâmicas: **0 em 20**.
3. **Portas fixas nos testes MCP HTTP** (3871–3873, 3831–3833) colidiam entre
   execuções concorrentes da suíte. Trocadas por porta livre escolhida pelo SO.
4. **`strings.trim_suffix` devolve fatia do original** — usar `delete` no
   resultado liberava a string de origem. Era a causa de um use-after-free que
   só apareceu quando `write_file` passou a validar caminho.

### Limitações conhecidas (não resolvidas aqui)

- `run_shell_command` continua sem sandbox. Um comando destrutivo pedido pelo
  modelo executa. Está no não-objetivos e precisa aparecer na documentação de
  instalação.
- O teto de 32 KB é por tool; um turno com 12 ciclos × 4 tools × 32 KB ainda
  estoura contexto (~1,5 MB). Limite agregado por turno fica para depois.
- `Retry-After` é lido por `parse_retry_after`, mas o provider ainda não captura
  cabeçalhos (`curl -D`), então na prática o backoff calculado é o que vale.
- Suíte `odin test` é estável isolada (0/20), mas 4 execuções simultâneas ainda
  disputam diretórios temporários fixos dos testes de memória.
