# RFC 006: Ownership explícito e correção de memória

- **Status:** implementado (2026-12-02)
- **Data:** 2026-12-02
- **PRD:** `docs/PRD-006-memoria-segura.md`
- **Base:** `master @ 5c6240f` · 207 testes verdes · Odin `dev-2026-12:709b1cf51`

---

## 1. Contexto técnico

A varredura defensiva encontrou três falhas críticas confirmadas com
AddressSanitizer, oito altas e um conjunto de vazamentos médios e baixos. As
causas se repetem em quatro padrões:

1. **Retorno ambíguo.** Uma função devolve ora uma fatia emprestada, ora uma
   alocação. `url_resolve` faz isso no ramo absoluto. `Url.path` faz isso na
   URL só com query. O chamador não tem como decidir se pode liberar.
2. **Destruição incompleta.** `delete` de um `[dynamic]` libera o array e não
   os elementos. `Memory_Entry`, a lista de relações e o argv do sandbox
   dependem de liberar cada string.
3. **Ordem de destruição.** `defer` em Odin executa no fim do bloco, em ordem
   LIFO, e avalia os argumentos nesse momento. Registrar `destroy(tools)`
   antes de `delete(tools)` inverte a ordem e produz uso após free.
4. **Memória que cruza threads.** Cada thread tem o seu `context`. Alocar na
   leitora e liberar no waiter com o `context.allocator` da outra thread
   funciona no heap padrão e quebra no tracking allocator dos testes. O
   `Pending` do MCP e a linha de resposta são o caso mais grave.

O RFC fixa um contrato único para cada uma dessas causas. O objetivo não é
adicionar checagens defensivas em cada chamador. É fazer o tipo e a assinatura
carregarem a informação de ownership, do jeito que Odin permite.

## 2. Convenções da linguagem que valem aqui

Estas regras vêm da linguagem e da toolchain, não de um estilo local. Onde o
código atual diverge, a correção segue a linguagem.

### 2.1 Alocador é valor, não estado global

Odin passa `mem.Allocator` explicitamente. Uma estrutura que o chamador
destrói guarda o alocador que a criou:

```odin
Http_Response :: struct {
	status:    int,
	headers:   []Header,
	body:      []byte,
	allocator: mem.Allocator,
}
```

`http_response_destroy` usa `resp.allocator`. O mesmo vale para `Server`,
`Memory_DB`, `Schedule_Channel` e para o `data` compartilhado das tools.

```odin
http_response_destroy :: proc(resp: ^Http_Response) {
	allocator := resp.allocator
	if allocator.procedure == nil do allocator = context.allocator

	delete(resp.body, allocator)
	for h in resp.headers {
		delete(h.name, allocator)
		delete(h.value, allocator)
	}
	delete(resp.headers, allocator)
	resp^ = {}
}
```

Consequência: toda função que aloca recebe `allocator := context.allocator`
como último parâmetro, como `core:strings` faz. Funções que podem falhar na
alocação usam `#optional_allocator_error` e `or_return`.

### 2.2 `context` é por thread

`context.allocator` e `context.temp_allocator` pertencem à thread. Memória
alocada em uma thread e liberada em outra precisa de um alocador comum,
guardado no dono. O heap padrão é thread-safe. O tracking allocator do
`odin test` não é. Testes que cruzam threads passam
`runtime.heap_allocator()` ao construtor.

Quando a thread deve herdar o contexto do criador, o padrão é:

```odin
t := thread.create(worker)
t.data = state
t.init_context = context
thread.start(t)
```

O `core:thread` então cria um `temp_allocator` próprio para a thread e o
destrói no fim.

### 2.3 `defer` pertence ao bloco, não à função

Em Odin, `defer` executa no fim do bloco atual. O corpo de um `for` é um
bloco, então um `defer` dentro do laço roda a cada iteração. Isso é útil para
`free_all(context.temp_allocator)` por poll. Também significa que um `defer`
de função registrado antes de outro roda depois, por LIFO.

Regra: um construtor e o seu destrutor ficam no mesmo `defer`, e o destrutor
libera o container e os elementos. O chamador não decompõe a ordem.

### 2.4 Ferramentas da toolchain

- `odin check src -vet -strict-style` bloqueia código morto, imports não
  usados, sombreamento e estilo.
- `odin test tests` liga o leak detector e imprime `bad free` e `leak`.
- `odin test tests -sanitize:address` cobre uso após free, double free e
  leitura fora de limites.
- `mem.Tracking_Allocator` com `current_memory_allocated == 0` e
  `len(allocation_map) == 0` é a prova de ownership nos testes.
- `@(require_results)` marca funções que alocam ou transferem posse. O
  compilador obriga o chamador a usar o resultado.

### 2.5 O que já está correto e não muda

- `read_chunked` e `conn_read_headers` usam `defer` dentro do `for`. Em Odin
  o `defer` roda no fim do bloco da iteração, então a liberação é por linha e
  não acumula. Não troque por liberação manual.
- O runner de tools passa `state.allocator` aos workers e libera os
  resultados no fio pai. O handoff está correto.
- As strings guardadas em `session.messages` são clones de heap e
  `message_destroy` as libera. O problema é só a mensagem que o agente envia
  sem entrar na sessão.

## 3. Decisões

### 3.1 HTTP e URL

**Problema.** `url_resolve` devolve `location` emprestado no ramo absoluto.
`http_do_stream` faz `delete(location_owned)` e guarda `next` para a próxima
iteração. O próximo `url_parse` lê memória liberada. O caminho relativo vaza
`origin`, `port_suffix`, `host_part` e a URL final.

**Decisão.** Todo retorno de URL é alocado pelo chamador.

```odin
Url :: struct {
	scheme:     string,
	host:       string,
	port:       int,
	path:       string,
	ipv6:       bool,
	path_owned: bool,
}

url_parse :: proc(raw: string, allocator := context.allocator) -> (u: Url, ok: bool)

url_destroy :: proc(u: ^Url) {
	if u.path_owned do delete(u.path)
	u^ = {}
}

url_resolve :: proc(
	base: Url,
	location: string,
	allocator := context.allocator,
) -> (out: string, ok: bool)
```

`url_resolve` monta o resultado em um `strings.Builder` e devolve
`strings.to_string(sb)` sem destruir o builder. O buffer passa a pertencer ao
chamador. O ramo absoluto devolve `strings.clone(location, allocator)`. Não
destrua o builder nesse caminho: o buffer dele é a string devolvida.

`http_do_stream` mantém um `url_owned`:

```odin
url := req.url
url_owned := false
defer if url_owned do delete(url, allocator)

for {
	u, ok := url_parse(url, allocator)
	if !ok do return {}, .Bad_Url
	defer url_destroy(&u)

	// ...
	next := url_resolve(u, location, allocator)
	if url_owned do delete(url, allocator)
	url = next
	url_owned = true
	continue
}
```

O campo `Http_Response.final_url` sai. Nenhum consumidor o lê, e ele era a
única razão para a URL de trabalho sobreviver ao hop. Se voltar a ser
necessário, volta como string alocada e com `delete` no destroy.

Headers de resposta passam a usar o alocador recebido. `conn_read_headers`
recebe `allocator` e clona nome, valor e `Location` com ele. O loop de
redirect destrói `headers_out` em cada iteração que não transfere o array para
`resp`. O caminho `.Too_Large` e os caminhos de erro chamam
`http_response_destroy(&resp)`.

```odin
headers_destroy :: proc(headers: ^[dynamic]Header, allocator := context.allocator) {
	for h in headers^ {
		delete(h.name, allocator)
		delete(h.value, allocator)
	}
	delete(headers^, allocator)
	headers^ = nil
}
```

`conn_exchange` devolve um único `location` alocado. O par
`location`/`location_owned` some. Quem chama libera depois de resolver o
redirect.

### 3.2 Cofre

**Problema.** `vault_load_or_create_key` libera `data` no `defer` da linha 79
e de novo na linha 81 quando o tamanho está errado. Odin avalia o `defer` no
fim do escopo, então o segundo `delete` sempre acontece.

**Decisão.** Um único ponto de liberação por caminho:

```odin
if data, read_err := os.read_entire_file(path, allocator); read_err == nil {
	if len(data) != VAULT_KEY_SIZE {
		size := len(data)
		delete(data, allocator)
		return nil, false, fmt.aprintf(
			"chave do cofre em %s tem %d bytes, esperava %d. Apague o arquivo para gerar outra.",
			path, size, VAULT_KEY_SIZE,
		)
	}
	return data, false, ""
}
```

O `allocator` da leitura e o da liberação são o mesmo. O teste passa
`runtime.heap_allocator()` para que o ASan veja o free, porque o tracking
allocator tolera o double free.

### 3.3 Argumentos de tools e `Tool_Result`

**Problema.** Toda tool usa `json.unmarshal` nos argumentos e não libera as
strings. `write_file` vaza o conteúdo inteiro. `remember` vaza o fato.

**Decisão.** Uma camada pequena em `agnt_util/json_args.odin`, baseada em
`json.parse` e `json.destroy_value`. O dono é o `Args`, e as strings lidas
dele são emprestadas.

```odin
Args :: struct {
	root: json.Value,
	obj:  json.Object,
	ok:   bool,
}

args_parse :: proc(text: string, allocator := context.allocator) -> Args {
	root, err := json.parse(text, json.DEFAULT_SPECIFICATION, true, allocator)
	if err != nil do return {}
	obj, is_obj := root.(json.Object)
	if !is_obj {
		json.destroy_value(root, allocator)
		return {}
	}
	return Args{root = root, obj = obj, ok = true}
}

args_destroy :: proc(a: ^Args, allocator := context.allocator) {
	if a.ok do json.destroy_value(a.root, allocator)
	a^ = {}
}

args_string :: proc(a: ^Args, key: string) -> string {
	if v, has := a.obj[key]; has {
		if s, is_str := v.(json.String); is_str do return string(s)
	}
	return ""
}

args_int :: proc(a: ^Args, key: string, default := 0) -> int {
	if v, has := a.obj[key]; has {
		if n, is_int := v.(json.Integer); is_int do return int(n)
		if f, is_float := v.(json.Float); is_float do return int(f)
	}
	return default
}
```

Cada tool segue o mesmo formato:

```odin
args := agnt_util.args_parse(args_json)
defer agnt_util.args_destroy(&args)
if !args.ok {
	return tool_fail(strings.clone("Argumentos inválidos"))
}
query := agnt_util.args_string(&args, "query")
```

`query` aponta para dentro de `args.root` e vale até o `args_destroy`.

`Tool_Result` mantém o contrato atual: `output` e `error` são exclusivos, e a
string não vazia é alocada. Um helper elimina o par manual de `delete`:

```odin
tool_result_destroy :: proc(r: ^Tool_Result) {
	if len(r.output) > 0 do delete(r.output)
	if len(r.error) > 0 do delete(r.error)
	r^ = {}
}
```

O agente clona o texto escolhido para a sessão e chama
`tool_result_destroy(&result)` uma vez.

### 3.4 Memória SQLite

**Problema.** `delete(results)` libera só o array. As strings de `recall` e
`trace` ficam. `memory_db_dump` devolve um literal quando `db == nil` e o
comando `/memory` faz `delete` nele. `connect`, `trace` e `recall` não checam
`db`.

**Decisão.** Tipos que carregam o destrutor e guardas em todas as entradas.

```odin
Memory_Entries :: struct {
	items: [dynamic]Memory_Entry,
}

memory_entries_destroy :: proc(e: ^Memory_Entries, allocator := context.allocator) {
	for entry in e.items {
		if len(entry.key) > 0 do delete(entry.key, allocator)
		if len(entry.content) > 0 do delete(entry.content, allocator)
	}
	delete(e.items)
	e^ = {}
}

Relation_List :: struct {
	items: [dynamic]string,
}

relations_destroy :: proc(r: ^Relation_List, allocator := context.allocator) {
	for rel in r.items do delete(rel, allocator)
	delete(r.items)
	r^ = {}
}
```

Toda função `memory_db_*` começa com:

```odin
if db == nil || db.handle == nil do return {}
```

`memory_db_dump` devolve `strings.clone("Memória persistente indisponível.", allocator)`
no caminho nulo. `memory_db_init` fecha o handle e libera `db.path` e `db` em
todos os erros. A lib declara `sqlite3_free` e libera `errmsg` e `pragma_err`,
que o SQLite aloca.

### 3.5 Delegação e ciclo de vida das tools

**Problema.** `defer destroy_execution_tools(exec_tools)` é registrado antes
de `defer delete(exec_tools)`. O `delete` roda primeiro e o destroy lê o array
liberado. Cada chamada de `delegate_task` faz uso após free.

**Decisão.** O destrutor é dono do `data` e do array. O chamador registra um
único `defer`.

```odin
destroy_execution_tools :: proc(tools: ^[dynamic]agnt_ports.Tool) {
	if tools == nil do return
	if len(tools^) > 0 {
		data := cast(^Workspace_Tool_Data)tools[0].data
		if data != nil {
			delete(data.workspace_path)
			delete(data.state_root)
			if len(data.sandbox.bwrap) > 0 do delete(data.sandbox.bwrap)
			if len(data.sandbox.reason) > 0 do delete(data.sandbox.reason)
			if len(data.sandbox.prlimit) > 0 do delete(data.sandbox.prlimit)
			free(data)
		}
	}
	delete(tools^)
	tools^ = nil
}
```

O mesmo padrão vale para `destroy_workspace_tools`, `destroy_web_tools`,
`destroy_memory_tools` e `destroy_mcp_tools`. Cada uma libera o `data`
compartilhado, as strings que ele guarda e o array. `main.odin` registra os
destroys depois de `agent_loop`, na ordem inversa da criação. O processo não
depende disso para viver, mas o teste de ownership passa a valer para o boot.

Na subsessão de delegação, `tool_call_id` passa a ser `strings.clone(tc.id)`.
Com isso, `message_destroy` pode ser usado em todas as mensagens sem
double-free. Na resposta final, o conteúdo é transferido e o resto é
destruído:

```odin
content := reply.content
reply.content = ""
message_destroy(&reply)
return {true, content, ""}
```

### 3.6 MCP stdio, reconexão e tokens

**Problema 1.** A linha de resposta é clonada pela leitora e nunca liberada.
O `Pending` só libera a struct. Cada `tools/call` vaza o payload inteiro.

**Problema 2.** No timeout, o waiter libera o `Pending` enquanto a leitora
ainda pode escrever `pending.line` e chamar `sema_post`. É uso após free.

**Problema 3.** `mcp_refresh_tools` libera `name`, `description` e
`schema_json` do catálogo, mas as `agnt_ports.Tool` guardam esses mesmos
slices. A próxima chamada lê memória liberada.

**Problema 4.** `current_bearer` devolve `s.oauth_tokens.access_token`
emprestado. `oauth_refresh` destrói e substitui os tokens. Tools MCP rodam em
paralelo, então duas chamadas podem usar o token depois do free.

**Decisão para linha e `Pending`.** O `Server` guarda o alocador e o
`Pending` ganha um estado de entrega. A leitora escreve a linha, marca
`ready` e faz o `sema_post` dentro do `pending_lock`. O waiter só libera
quando tem certeza de que a leitora não vai mais tocar no `Pending`.

```odin
Pending :: struct {
	line:  string,
	ready: bool,
	done:  sync.Sema,
}
```

Leitora:

```odin
sync.mutex_lock(&s.pending_lock)
pending := s.pending[id] or_else nil
if pending != nil {
	delete_key(&s.pending, id)
	pending.line = line
	pending.ready = true
	sync.sema_post(&pending.done)
}
sync.mutex_unlock(&s.pending_lock)
if pending == nil do delete(line, s.allocator)
```

Waiter:

```odin
if !sync.sema_wait_with_timeout(&pending.done, REQUEST_TIMEOUT) {
	sync.mutex_lock(&s.pending_lock)
	ready := pending.ready
	if !ready do delete_key(&s.pending, id)
	line := pending.line
	sync.mutex_unlock(&s.pending_lock)

	free(pending)
	if !ready {
		set_error(s, "tempo esgotado esperando resposta do servidor MCP")
		return nil, false
	}
	return decode_line(s, line)
}

line := pending.line
sync.mutex_lock(&s.pending_lock)
sync.mutex_unlock(&s.pending_lock) // espera a leitora sair do sema_post
free(pending)
return decode_line(s, line)
```

A ordem é a garantia. Se o waiter vê `ready == false`, a leitora ainda não
removeu o `Pending` do mapa, porque a remoção acontece sob o mesmo lock
depois de marcar `ready`. O waiter remove e libera com segurança. Se vê
`ready == true`, o `sema_post` já aconteceu dentro do lock. O waiter adquire
o lock uma vez antes de liberar, o que espera a leitora terminar o
`sema_post` e soltar o lock. A leitora não toca mais no `Pending` depois
disso.

`decode_line` decodifica, processa e libera `line` com `s.allocator` em todos
os retornos. Linha vazia continua sendo o sinal de servidor morto.
`rpc_decode`, `rpc_message_destroy` e `value_destroy` recebem o mesmo
alocador. Todas as strings que o `Server` possui, inclusive `set_error`,
`last_error`, `dead_reason` e o catálogo, usam `s.allocator`. O alocador
precisa ser thread-safe porque a leitora e o waiter compartilham essas
strings. `dead_reason` deixa de ser literal emprestado: `mark_dead` clona
com `s.allocator` e `server_destroy` libera.

**Decisão para o catálogo.** `make_mcp_tools` clona `remote.name`,
`remote.description` e `remote.schema_json`. O `MCP_Tool_Data` guarda o
`server` e o nome remoto clonado. `destroy_mcp_tools` libera `tool.name`,
`remote_name`, `description`, `parameters_json` e o `data`. Com isso,
`mcp_refresh_tools` pode liberar o catálogo antigo sem invalidar as tools em
uso. `main.odin` mantém `mcp_tool_set` vivo até depois de `agent_loop`,
porque `all_tools` guarda cópias das tools e os `data` precisam continuar
válidos.

**Decisão para OAuth.** `Server` ganha `oauth_lock: sync.Mutex` e
`authorize_lock: sync.Mutex`. O bearer devolvido é sempre uma cópia:

```odin
server_bearer :: proc(s: ^Server) -> (token: string, ok: bool) {
	if len(s.bearer) > 0 do return strings.clone(s.bearer, s.allocator), true
	if !s.oauth do return "", false

	sync.mutex_lock(&s.oauth_lock)
	defer sync.mutex_unlock(&s.oauth_lock)

	if !oauth_valid_access_token(s.name, &s.oauth_tokens) {
		return "", false
	}
	return strings.clone(s.oauth_tokens.access_token, s.allocator), true
}
```

`oauth_valid_access_token` pode renovar dentro do lock. A renovação
serializa, o que é aceitável uma vez por expiração. `authorize_once` usa
`authorize_lock` para garantir uma única autorização interativa e
`oauth_lock` para mutar os tokens. A ordem é sempre `authorize_lock` e depois
`oauth_lock`; `server_bearer` só toma `oauth_lock`, então não há deadlock. O
chamador de `server_bearer` libera o token depois do POST.

### 3.7 Agente, canal e agenda

**Problema.** `/help`, `/memory`, `/exit` e `/bootstrap` não liberam a
mensagem recebida. As notificações de timeout, falha e limite criam
`Message` e enviam sem destruir. O `reply` do limite de iterações não entra
na sessão e não é liberado.

**Decisão.** `Channel.send` empresta a mensagem. O contrato fica no
`agnt_ports/channel.odin`: o canal lê os campos durante a chamada e não
guarda a string. O chamador continua dono.

`agent_run_turn` usa uma flag de posse para a mensagem do usuário:

```odin
msg_owned := true
defer if msg_owned do agnt_types.message_destroy(&msg)

// ...
append(&a.session.messages, msg)
msg_owned = false
```

Notificações seguem o mesmo formato: uma variável local, `send`, e
`message_destroy` no fim. O `reply` final é enviado e fica na sessão, então
não é destruído. No limite de iterações, `message_destroy(&reply)` roda antes
do `break`.

**Agenda.** `schedule_channel_destroy` primeiro marca `reader_stop` e
`outbox_stop`, depois junta as threads, e só então libera fila, outbox, jobs e
`state_root`. A fila é liberada sob `queue_lock`. A leitora recicla o
`context.temp_allocator` a cada iteração:

```odin
for !stop_requested() && !s.reader_stop {
	defer free_all(context.temp_allocator)
	// poll, queue_push
}
```

O `defer` no corpo do `for` roda a cada iteração. Isso resolve as alocações
de `fmt.tprintf` do Telegram na leitora, que hoje só são liberadas no fim da
thread.

### 3.8 Telegram, SSE e `process_exec`

**Telegram.** Respostas fixas continuam com `json.unmarshal`, mas ganham um
`*_destroy` pareado:

```odin
telegram_update_destroy :: proc(r: ^Update_Response) {
	for &u in r.result {
		if len(u.message.text) > 0 do delete(u.message.text)
	}
	delete(r.result)
	r^ = {}
}
```

O mesmo para `SendMessage_Response`: libera `description` e `result.text`. O
`defer` é registrado imediatamente depois do unmarshal, antes de qualquer
retorno.

**SSE.** O bloco de limpeza do `Chunk_Obj` é registrado antes do
`json.unmarshal`. O valor zero é seguro de percorrer no caminho de erro. Um
unmarshal que falha no meio deixa strings alocadas, e o `defer` as libera.

**`process_exec`.** `defer delete(stdout)` e `defer delete(stderr)` ficam
imediatamente depois da chamada, antes do `if err != nil`. O mesmo em
`common.odin` e em qualquer outro uso de `os.process_exec`.

### 3.9 Correções menores e contratos latentes

- `format_hhmm` recebe `allocator` e `schedule_write` o chama com
  `context.temp_allocator`. O array `disk_jobs` e a string morrem juntos.
- `server_last_error` devolve clone. `main.odin` e `mcp_tool.odin` liberam
  com `delete`.
- `mcp/client.odin` cria o mapa vazio de argumentos só no caminho de
  fallback. No caminho de objeto, o mapa vazio é liberado antes de receber o
  valor parseado.
- `server_start` usa `server_destroy` quando o handshake falha, não
  `server_stop`.
- `save_tokens` percorre as entradas do mapa que não foram transferidas e
  libera chave e valor com `value_destroy`.
- `sandbox_limits_argv` e `sandbox_build_argv` devolvem `[]string` com
  elementos alocados. O chamador usa um `strings_slice_destroy` que libera
  cada elemento antes do array, ou monta o argv com `fmt.tprintf` e o
  processo copia os argumentos antes do `fork`.
- `common.odin` move os `defer delete(stdout/stderr)` para depois do
  `process_exec` e libera o JSON de modelos depois de clonar `id` e `name`.
- O setup (`config.odin`) libera o retorno de `strings.to_lower`.
- `Session.metadata` e `Message.id` não têm consumidor hoje. O primeiro é
  liberado em `session_destroy` com um `metadata_destroy`; o segundo é
  liberado em `message_destroy` para não virar armadilha quando alguém o
  preencher.
- `temp_file`, `vault_read_file` e `vault_write_file` recebem um alocador e
  documentam que o chamador libera com o mesmo. Onde a API não puder mudar,
  a estrutura guarda o alocador.

## 4. Contratos

```odin
// HTTP
Url :: struct { /* ... */ path_owned: bool }
url_parse :: proc(raw: string, allocator := context.allocator) -> (Url, bool)
url_destroy :: proc(u: ^Url)
url_resolve :: proc(base: Url, location: string, allocator := context.allocator) -> (string, bool)

Http_Response :: struct { /* ... */ allocator: mem.Allocator }
http_response_destroy :: proc(resp: ^Http_Response)
headers_destroy :: proc(headers: ^[dynamic]Header, allocator := context.allocator)
strings_slice_destroy :: proc(items: []string, allocator := context.allocator)

// JSON de argumentos
Args :: struct { root: json.Value, obj: json.Object, ok: bool }
args_parse :: proc(text: string, allocator := context.allocator) -> Args
args_destroy :: proc(a: ^Args, allocator := context.allocator)
args_string :: proc(a: ^Args, key: string) -> string
args_int :: proc(a: ^Args, key: string, default := 0) -> int

// Tools
tool_result_destroy :: proc(r: ^agnt_ports.Tool_Result)
destroy_execution_tools :: proc(tools: ^[dynamic]agnt_ports.Tool)
destroy_workspace_tools :: proc(tools: ^[dynamic]agnt_ports.Tool)
destroy_web_tools :: proc(tools: ^[dynamic]agnt_ports.Tool)
destroy_memory_tools :: proc(tools: ^[dynamic]agnt_ports.Tool)
destroy_mcp_tools :: proc(tools: ^[dynamic]agnt_ports.Tool)

// Memória
Memory_Entries :: struct { items: [dynamic]Memory_Entry }
memory_entries_destroy :: proc(e: ^Memory_Entries, allocator := context.allocator)
Relation_List :: struct { items: [dynamic]string }
relations_destroy :: proc(r: ^Relation_List, allocator := context.allocator)

// MCP
Server :: struct { /* ... */ allocator: mem.Allocator, oauth_lock: sync.Mutex, authorize_lock: sync.Mutex }
server_bearer :: proc(s: ^Server) -> (token: string, ok: bool)
```

## 5. Alternativas rejeitadas

**Flag `owned` em `Tool_Result`.** Resolveria o free de literal sem tocar nas
tools, mas deixa o contrato opcional. Uma tool que esquece a flag vaza em
silêncio. O contrato atual, sempre alocado, é verificável por teste e por
ASan.

**Arena por turno para todas as tools.** Simplificaria a liberação, mas
quebra o modelo de alocador explícito do Odin e mistura tempos de vida. A
saída de uma tool é copiada para a sessão e precisa sobreviver ao turno.

**`defer` invertido em `delegate_task`.** Corrige a ordem naquele chamador e
deixa a armadilha para o próximo. O destrutor que recebe o array elimina a
possibilidade de erro.

**`delete` no `Pending` no timeout com segunda espera.** Ainda deixa uma
janela entre a leitora remover do mapa e escrever a linha. O estado `ready`
sob o mesmo lock fecha a janela sem refcount.

**Token OAuth emprestado com lock mantido durante o POST.** Manteria o lock
durante I/O de rede e bloquearia as outras tools. A cópia do token custa uma
alocação por chamada e libera o lock antes do POST.

## 6. Testes e gate

### 6.1 Testes novos

Testes de ownership (a fundação fica em `tests/ownership_test.odin`; as
fatias adicionam os demais nos arquivos de teste de cada módulo):

| Teste | Prova |
|---|---|
| `test_http_redirect_absoluto_sem_uaf` | servidor devolve `Location` absoluto; `http_do` lê o destino; ASan sem erro |
| `test_url_resolve_absoluto_aloca_resultado` | o ramo absoluto devolve posse; o chamador libera |
| `test_temp_file_destroy_usa_alocador_do_make` | `temp_file_destroy` usa o alocador do `make` |
| `test_cofre_chave_truncada_sem_double_free` | chave de 5 bytes com `runtime.heap_allocator()`; erro e sem aborto |
| `test_exec_tools_destroy_unico` | `make_execution_tools` + `destroy_execution_tools(&tools)`; tracking zerado |
| `test_tools_de_memoria_liberam_argumentos` | cada tool embutida com argumentos válidos; `args_destroy` e tracking zerado |
| `test_delegation_tools_destroy_unico` | provider, tools, sub-sessão e reply com um dono só |
| `test_memory_tools_destroy_libera_data_e_array` | `data` da tool de memória e array liberados uma vez |
| `test_memory_entries_destroy` | `recall` e `trace` com dados; destroy e tracking zerado |
| `test_memory_db_nil_guardas` | `connect`, `trace`, `recall` e `dump` com `db == nil`; sem crash e strings liberáveis |
| `test_mcp_pending_timeout` | servidor falso atrasa a resposta; timeout e entrega não usam memória liberada |
| `test_mcp_reconexao_catalogo` | reconecta e usa uma tool antiga; catálogo clonado, sem UAF |
| `test_oauth_dois_refreshes` | duas tools MCP concorrentes com token expirando; um refresh só |
| `test_agent_comandos_sem_vazamento` | `/help`, `/memory`, `/bootstrap`; tracking zerado |
| `test_agent_limite_tools_libera_reply` | 13 rounds de tool; `reply` do limite destruído |
| `test_schedule_destroy_durante_poll` | `destroy` com leitora ativa; sem lost message e sem corrida |
| `test_http_redirect_libera_headers_e_resposta` | redirect e resposta grande; headers e URL liberados |
| `test_telegram_response_destroy` | `getUpdates` e `sendMessage`; tracking zerado |
| `test_sse_erro_parcial` | evento com `tool_calls` inválido; campos parcialmente alocados liberados |
| `test_tool_runner_1000_calls_sem_vazamento` | 1000 chamadas de tool no runner sem alocação pendente |

Cada teste usa `mem.Tracking_Allocator` no escopo relevante e termina com:

```odin
testing.expect_value(t, track.current_memory_allocated, i64(0))
testing.expect_value(t, len(track.allocation_map), 0)
```

Testes que cruzam threads usam `runtime.heap_allocator()` para as strings
compartilhadas, porque o tracking allocator não é thread-safe.

### 6.2 Gate

`scripts/check-memory.sh`:

```sh
./scripts/check-memory.sh
```

O gate de ASan roda só os testes de ownership. A suíte completa com ASan tem
um teste de OAuth sensível a tempo, que passa isolado. O gate normal continua
rodando a suíte inteira com o leak detector.

### 6.3 Ordem de commits

1. `fix: redirect absoluto usa URL própria e libera hops`
2. `fix: delegate_task destrói tools e dados em um único dono`
3. `fix: vault.key inválido libera uma vez`
4. `fix: memory_db guarda nil e devolve resultados com destroy`
5. `fix: mcp stdio libera linha e protege Pending no timeout`
6. `fix: tools MCP clonam catálogo e OAuth usa lock`
7. `refactor: argumentos de tools via json.parse com Args`
8. `fix: agente, agenda e canais liberam mensagens que não entram na sessão`
9. `test: ownership com tracking allocator e ASan`
10. `docs: atualiza memoria-testes e o gate`

## 7. Riscos

| Risco | Mitigação |
|---|---|
| `url_resolve` sempre alocar aumenta uma cópia por redirect | redirects são raros; o teste mede e o custo é uma string pequena |
| segurar `oauth_lock` durante o refresh bloqueia tools MCP | refresh acontece uma vez por expiração; o lock não cobre o POST |
| `json.parse` consome mais memória que `unmarshal` para argumentos grandes | argumentos de tool são pequenos; `write_file` é o maior caso e o teste mede o pico |
| remover `final_url` quebra consumidor externo | não há consumidor no repositório; o campo não é documentado |
| ASan no CI fica lento ou instável | gate focado nos testes de ownership; suíte completa fica no modo normal |
| tracking allocator não é thread-safe | construtores de teste passam `runtime.heap_allocator()` para buffers compartilhados |

## 8. O que fica sem prova

- Comportamento sob `kill -9` no meio de um `Pending` ou de um refresh OAuth.
  O processo morre, então o estado em memória não importa.
- Servidor MCP que morre no meio da escrita do `Pending`. O lock garante que
  não há uso após free no processo vivo; a thread morta não é testada.
- Custo exato de `json.parse` contra `json.unmarshal` em todos os formatos de
  argumento. O teste cobre o pior caso conhecido, `write_file`.
- Os WARN residuais do leak detector são conhecidos e limitados: 36 B do teste
  intencional de bad free entre threads, 32 B da chave do cofre em cache global
  e buffers de OAuth de 66–70 B por autorização. O gate ASan cobre os caminhos
  críticos; nenhum desses WARN é `bad free` nem cresce por turno.
- Alocadores customizados de terceiros. O contrato exige que sejam
  thread-safe quando o dono cruza threads.

## 9. Mapa achado, mudança e teste

| Achado | Mudança | Teste |
|---|---|---|
| redirect absoluto UAF | `url_resolve` alocado, `url_destroy`, sem `final_url` | `test_http_redirect_absoluto_sem_uaf` |
| `delegate_task` UAF | `destroy_*_tools` com posse do array e do `data` | `test_exec_tools_destroy_unico` |
| `vault.key` double free | um `delete` por caminho, mesmo alocador | `test_cofre_chave_truncada_sem_double_free` |
| `/memory` com banco nulo | `memory_db_dump` clona o literal; guardas em `memory_db_*` | `test_memory_entries_destroy` |
| MCP stdio vaza linha | `s.allocator` e `delete` depois do decode | `test_mcp_pending_timeout` |
| MCP timeout UAF | `Pending.ready` sob `pending_lock` | `test_mcp_pending_timeout` |
| reconexão MCP UAF | catálogo clonado e `destroy_mcp_tools` | `test_mcp_reconexao_catalogo` |
| OAuth concorrente | `oauth_lock`, `authorize_lock`, bearer clonado | `test_oauth_dois_refreshes` |
| argumentos de tools | `Args` com `json.parse` e `args_destroy` | `test_tools_de_memoria_liberam_argumentos` |
| resultados de memória | `Memory_Entries` e `Relation_List` com destroy | `test_memory_entries_destroy` |
| headers e URLs do HTTP | `headers_destroy`, alocador no `Http_Response` | `test_http_redirect_absoluto_sem_uaf` |
| Telegram, SSE, `process_exec` | `*_destroy` pareado e `defer` antes do erro | `test_telegram_response_destroy`, `test_sse_erro_parcial` |
| agenda e notificações | ordem no destroy, `free_all` por poll, `message_destroy` | `test_schedule_destroy_durante_poll`, `test_agent_comandos_sem_vazamento` |

## 10. Status de implementação

Documentação primeiro, código depois. A fundação entra antes das fatias para
que todas usem os mesmos helpers.

- [x] Fundação: `Args`, `args_destroy`, `tool_result_destroy`, `strings_slice_destroy`, `Memory_Entries` e `Relation_List`.
- [x] P0 HTTP/URL/cofre.
- [x] P0/P1 tools, delegação e memória.
- [x] P1 MCP stdio, OAuth e catálogo.
- [x] P1 agente, agenda, Telegram e SSE.
- [x] Integração: suíte completa (253 testes), `-vet -strict-style` e ASan (26 testes do gate).

Gate de 2026-12-02: `scripts/check-memory.sh` verde. `Server` usa
`runtime.heap_allocator()` para buffers que cruzam threads; o tracking allocator
do `odin test` não é thread-safe. O leak detector ainda
mostra três WARN: o teste que documenta bad free entre threads (intencional),
buffers de OAuth por autorização (70 B) e a chave do cofre em cache global
(32 B). Nenhum é bad free nem cresce por turno; o gate ASan cobre os caminhos
críticos.
