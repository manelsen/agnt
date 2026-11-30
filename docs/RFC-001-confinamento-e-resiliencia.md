# RFC 001 — Confinamento de workspace, tetos de contexto e resiliência de turno

- **Status:** aceito (implementação em curso)
- **Data:** 2026-11-29
- **PRD:** `docs/PRD.md`
- **Base:** `master` @ `37c1d16` · 64 testes verdes

---

## 1. Contexto técnico

O agente é um loop único em `src/agnt_core/agent.odin`:

```
poll(canal) → trim_history → [monta extra_system] → provider.complete
   → se tool_calls: run_tool_calls (pool, ordem preservada) → repete
   → se mensagem final: channel.send → volta ao poll
```

As tools chegam como `agnt_ports.Tool` (struct com ponteiro de função). O pool
de execução (`agnt_core/tool_runner.odin`) roda até 4 em paralelo, com exclusão
por `resource`.

O ponto comum para as correções de R1 e R2 é que **toda** tool passa por
`run_tool_calls` → `run_one` → `tool.execute(...)`. Isso dá um lugar único de
interceptação para aplicar políticas, sem tocar em cada tool.

Para R3, o ponto único é `Compatible_Provider.complete` → `http_post`/`curl`.
Para R4, é o `for` interno de `agent_loop`.

---

## 2. Decisão central: política no runner, não em cada tool

### Alternativas consideradas

**A. Validar dentro de cada tool.** `read_file`, `write_file`, `list_files`
chamam `workspace_resolve()`. Prós: erro perto da origem, mensagem específica.
Contras: uma tool nova esquece a chamada e o buraco volta; três cópias da mesma
regra.

**B. Middleware no executor** (`run_tool_calls` aplica validação e truncamento
antes/depois de `execute`). Prós: uma implementação, vale para tool nova e para
tool MCP de terceiro automaticamente. Contras: o middleware não conhece a
semântica de cada tool (o que é "um caminho" dentro de um JSON arbitrário).

**C. Híbrido (escolhido).** Duas camadas com papéis distintos:
- **Camada 1 — por tool, semântica:** `read_file`/`write_file`/`list_files`
  resolvem e validam o campo `path`, que só elas sabem interpretar. Rejeitam com
  erro acionável.
- **Camada 2 — no runner, invariante:** todo output que entra no histórico passa
  por truncamento. Vale para qualquer tool, inclusive MCP, sem confiar em quem
  escreveu a tool.

A camada 2 é o que garante que uma tool nova (ou um servidor MCP malicioso que
devolve 10 MB de texto) não infla o contexto. A camada 1 é onde é possível dar
mensagem útil.

### Consequência para tools MCP

Tools MCP expõem o mesmo `execute`. O truncamento de R2 no runner cobre o caso
de um servidor remoto devolver payload gigante. Isso é intencional: o cliente não
deve confiar no servidor.

---

## 3. R1 — Confinamento de caminho

### API

```odin
// src/adapters/tools/workspace.odin

// Resolve `requested` contra `root` e garante que o resultado está dentro de
// `root`. Devolve o caminho absoluto normalizado, ex.: "/w/ws/a/b.txt".
// Falha quando: o caminho escapa, ou contém componente que só se resolve por
// symlink para fora.
workspace_resolve :: proc(root, requested: string, allocator := context.allocator) -> (path: string, ok: bool, reason: string)
```

### Algoritmo

1. Se `requested` for absoluto, **rejeitar** (não há caso de uso legítimo dentro
   do contrato atual; ver decisão D2).
2. Concatenar `root + "/" + requested` e normalizar lexicalmente:
   - dividir por `/`
   - `.` → descarta; `..` → remove o componente anterior **se ele não for o
     próprio root**; se `..` tentar sair do root → rejeita na hora.
   - componentes vazios → descarta.
3. `os.stat` no resultado (quando existir): se for symlink ou caminho que resolva
   para fora, rejeitar. Para arquivo que ainda não existe (caso de `write_file`),
   validar o **diretório pai** da mesma forma.
4. Comparação final é feita sobre a string normalizada com prefixo
   `root + "/"` — nunca `strings.has_prefix(root)` puro, que aceitaria
   `/w/workspace-evil` para root `/w/workspace`.

### Por que normalização lexical e não `realpath` puro

`realpath` exige que o arquivo exista, o que quebra `write_file` para arquivo
novo. A checagem de symlink é feita separadamente, só sobre o que existe. Fica
determinístico e testável sem depender de estado do filesystem além do que o
teste cria.

### Decisão D2 — caminho absoluto é rejeitado

O PRD deixou em aberto. Decisão: **rejeitar** por padrão. Motivo: a mensagem de
erro fica trivial ("caminho absoluto não é permitido; use caminho relativo ao
workspace") e elimina uma classe inteira de bugs. Quem precisar de acesso amplo
usa `run_shell_command`, que é explicitamente poderoso e não finge ser
confinado. Se depois aparecer necessidade real, entra `workspace_allow: []string`
na config — o código já nasce com o `root` como parâmetro, então a extensão é
local.

### Mensagem de erro ao modelo

Formato: `Erro: caminho '<pedido>' está fora do workspace. Use caminhos relativos à raiz do workspace.`
O modelo consegue se corrigir sem tentativa e erro.

---

## 4. R2 — Teto de saída de tool

### Onde aplicar

Em `run_tool_calls`, ao materializar `Tool_Outcome` — **não** dentro de cada
`execute`. Assim:

- tools com `resource = "workspace"` e tools MCP passam pela mesma regra;
- o limite é uma política do agente, não uma escolha da tool;
- um teste pode injetar uma tool de mentira que devolve 1 MB e verificar o corte.

### Semântica do truncamento

```odin
MAX_TOOL_OUTPUT :: 32 * 1024  // bytes

// Corta em limite de caractere UTF-8 (nunca no meio de um code point) e
// acrescenta marcador dizendo o quanto ficou de fora.
truncate_tool_output :: proc(text: string, limit: int = MAX_TOOL_OUTPUT) -> (out: string, truncated: bool)
```

Marcador:

```
\n\n[saída truncada: 1.234.567 bytes no total, exibidos os primeiros 32.768]
```

Regras:
- **Truncar não é falhar.** `success` continua `true`; o modelo recebe o começo e
  sabe que foi cortado. Falhar faria o modelo desistir de uma tool que funcionou.
- Corte em code point: olhar para trás até um byte que não seja `0b10xxxxxx`.
  Cortar no meio de um UTF-8 produz JSON inválido na próxima requisição.
- O tamanho total é calculado antes de cortar, para o marcador ser exato.

### Por que 32 KB

Ordem de grandeza: 32 KB ≈ 8–10 mil tokens. Com `MAX_HISTORY_MESSAGES = 40`,
o pior caso teórico fica em ~400 mil tokens, ainda acima do que qualquer modelo
aceita — por isso R2 sozinho não basta e precisa do limite de iterações (R4).
Mas 32 KB resolve o caso comum (um `read_file` de arquivo grande) sem obrigar o
modelo a fazer leitura paginada na maioria das vezes.

**Limitação conhecida e registrada:** um turno com 12 iterações e 4 tools cada,
todas devolvendo 32 KB, ainda estoura contexto (~1,5 MB). O limite por turno
agregado fica para uma rodada futura; o que se resolve aqui é o caso de uma tool
isolada com payload absurdo.

---

## 5. R4 — Limite de iterações

```odin
MAX_TOOL_ITERATIONS :: 12
```

Contador incrementado a cada ciclo de tool call. Ao atingir o teto:

1. envia ao canal: `Parei após 12 ciclos de ferramentas sem chegar a uma resposta final.`
2. `break` do loop interno (volta ao `poll` normalmente).

Não descartar a sessão: o histórico fica como está e o usuário pode pedir
continuação. Alternativa descartada: limpar o histórico automaticamente — perde
contexto do que o agente já fez, e o usuário não fica sabendo.

---

## 6. R5 — Falha de MCP isolada

O problema atual: `server_call_tool` devolve `ok=false` quando o servidor morreu,
e `mcp_tool_exec` transforma isso em `Tool_Result{false, "", "Falha ..."}`. Isso
já está correto no nível da tool — o que falta é **não derrubar o turno**.

No `agent_loop`, a falha de uma tool hoje produz uma mensagem `.Tool` com o erro
como `content`, e o loop continua. Então o comportamento já é isolado para o
turno. O que não existe é **reconexão**: depois de `mark_dead`, todas as chamadas
seguintes falham até o processo reiniciar.

Decisão: **uma tentativa de reconexão por servidor, por turno**, antes de marcar
como indisponível. Implementação:

```odin
// em Server
reconnect_attempted_at: time.Time  // limite de 1 tentativa a cada 30 s
```

`server_call_tool` que encontra `dead` chama `server_reconnect` no máximo uma vez
por janela. Isso evita o pior cenário: servidor morto derrubando todos os turnos
seguintes, e reconexão em loop a cada tool.

Alinhar `REQUEST_TIMEOUT` de 120 s para 60 s (igual ao HTTP): 2 min parado é
tempo demais para o usuário descobrir que o servidor travou.

---

## 7. R3 — Retry no provider

### Estrutura

```odin
// src/adapters/providers/common.odin
Retry_Policy :: struct {
    max_attempts: int,      // 3
    base_delay:   time.Duration, // 1s
    max_delay:    time.Duration, // 30s
}

classify_retryable :: proc(http_status: int, curl_exit: int, body: string) -> (retry: bool, retry_after: time.Duration)
```

Retentável: HTTP 429, 5xx, curl exit 6/7/28 (DNS, conexão, timeout).
Não retentável: 400, 401, 403, 404, 422, e erro de parse de resposta.

### Backoff

`delay = min(base * 2^(n-1), max)` com jitter de ±25% para evitar sincronia
quando vários agentes batem no mesmo provedor.

`Retry-After` (segundos ou data HTTP) tem precedência sobre o cálculo — é o
servidor dizendo exatamente quando voltar.

### Onde

Dentro de `complete`, envolvendo a chamada que hoje está em `http_post`. O
contrato externo (`complete` devolve `(Message, bool)`) **não muda**, então
`agent.odin` e os testes de provider continuam válidos.

### Observabilidade

Cada retry imprime `[Compat] tentativa 2/3 em 2s (HTTP 429)`. Sem isso, testar
comportamento sob falha fica impossível — e o usuário não entende por que a
resposta demorou.

### Risco: `run_shell_command` e `/tmp` limpo entre chamadas

Os testes de retry usam um mock HTTP local com falhas programadas, não espera
real de rede. O teste do backoff usa `base_delay` curto injetado (10 ms) para
não gastar segundos na suíte.

---

## 8. Compatibilidade e migração

Nenhuma mudança quebra chamador externo:

- `Tool_Result` inalterado; truncamento acontece depois de `execute`.
- `complete` mantém assinatura.
- `Tool.resource` já existe; nada novo obrigatório.
- `workspace_resolve` é função nova em `workspace.odin`, exportada para teste.

**Única mudança de comportamento visível:** `read_file` com caminho absoluto
passa a falhar. Documentar no README e no texto de ajuda da tool.

---

## 9. Estratégia de teste

| Área | Tipo | Arquivo |
|------|------|---------|
| `workspace_resolve` | unitário puro, sem fs quando possível | `tests/workspace_test.odin` (novo) |
| Traversal ponta a ponta | integração com fs temporário real | idem |
| Truncamento | unitário (UTF-8, tamanho exato, marcador) | `tests/tool_runner_test.odin` |
| Limite de iterações | mock de LLM em processo, sempre pedindo tool | `tests/agent_loop_test.odin` (novo) |
| Retry | mock HTTP com falhas programadas | `tests/provider_retry_test.odin` (novo) |
| MCP morto/resiliente | já coberto por `fake_dying_mcp.py`; estender | `tests/mcp_integration_test.odin` |

Casos de borda obrigatórios em `workspace_resolve`:

```
""                    → rejeita (vazio)
"."                   → aceita (= raiz)
"./a/./b"             → aceita, normaliza para "a/b"
"a/../b"              → aceita ("b")
"../x"                → rejeita
"a/../../x"           → rejeita
"/etc/passwd"         → rejeita (absoluto)
"a//b"                → aceita ("a/b")
".."                  → rejeita
"a/.."                → aceita ("" = raiz)
"link_para_fora/f"    → rejeita (symlink)
"workspace-evil/f"    → rejeita se root é ".../workspace" (teste do prefixo)
```

---

## 10. Plano de execução

| Estágio | Entrega | Critério de saída |
|---------|---------|-------------------|
| 1 | `workspace_resolve` + uso em `read_file`/`write_file`/`list_files` + truncamento no runner | Testes de traversal e de 1 MB verdes; suíte antiga verde |
| 2 | `MAX_TOOL_ITERATIONS`, reconexão MCP, timeout 60 s | Mock de loop termina; servidor morto reconecta uma vez |
| 3 | Retry no provider | 429×2 + 200 conclui; 401 não retenta |
| 4 | Higiene (vet, `.env`, `save_tokens`, offset do Telegram) | `-vet` limpo |

O estágio 1 é o que remove o dano explorável hoje e é o primeiro a entrar.

---

## 11. Notas de implementação (o que o código ensinou)

Pontos que só apareceram ao escrever e que valem para quem mexer depois.

### 11.1 `strings.trim_suffix` não aloca

Devolve uma **fatia** do argumento. `defer delete(strings.trim_suffix(root, "/"))`
libera o buffer de `root`, não uma cópia. Isso produziu um use-after-free que só
se manifestou quando `write_file` começou a validar o caminho: o
`workspace_path` da tool era liberado na primeira escrita e a leitura seguinte
lia memória morta. **Regra:** qualquer função que devolva caminho normalizado
deve alocar explicitamente (`strings.concatenate`), nunca reaproveitar fatia.

### 11.2 `thread.create(...)` lê `t.data` uma única vez

A thread leitora do MCP faz `s := cast(^Server)t.data` na primeira linha. Na
primeira versão da reconexão eu criava uma struct temporária, subia a thread
apontando para ela e liberava a struct depois de copiar os campos — a thread
continuou escrevendo no endereço liberado e todas as requisições passaram a
esperar 120 s (o timeout). Por isso `stdio_spawn(s)` reconstrói o estado
**dentro** do `Server` que os chamadores já conhecem.

### 11.3 Truncar não é falhar

No runner, `success` é preservado; só o campo (`output` ou `error`) é cortado e
recebe marcador. Fazer a tool falhar por tamanho levaria o modelo a desistir de
uma tool que funcionou.

### 11.4 Streaming e retry não combinam quando o texto já saiu

`compatible_streaming_with_retry` só repete se **nada** foi emitido para o
usuário. Repetir depois do primeiro token duplicaria o conteúdo na tela. O
terceiro valor de retorno de `compatible_streaming_once` (`emitted`) existe
exatamente para isso.

### 11.5 Portas fixas em teste

Duas execuções da suíte (ou um resíduo de execução anterior) disputavam
3871/3872/3873 e 3831–3833, e o sintoma era "servidor HTTP falso deveria
conectar" — mensagem que aponta para o mock, não para a causa. `free_port()`
reserva uma porta com `listen_tcp(..., 0)`, lê o número com `bound_endpoint` e
fecha; o mock a usa logo em seguida.

### 11.6 Validação de symlink sem `realpath`

`realpath` exige que o arquivo exista, o que quebra `write_file` para arquivo
novo. A solução é resolver componente a componente com `os.read_link` a partir
da raiz: pega symlink no meio do caminho e não depende de o destino existir.

### 11.7 Comparação de prefixo

`strings.has_prefix(root)` sozinho aceitaria `/w/workspace-evil` para raiz
`/w/workspace`. Toda comparação usa `root + "/"` como prefixo, com caso
explícito para o próprio root.
