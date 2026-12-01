package mcp

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:thread"
import "core:strings"
import "core:time"
import "core:sys/linux"
import "core:sys/posix"

// Versão do protocolo anunciada pelo cliente. Servidores respondem com a
// versão que efetivamente vão usar.
PROTOCOL_VERSION :: "2025-06-18"

// Tempo máximo esperando uma resposta (o servidor pode fazer I/O demorado).
REQUEST_TIMEOUT :: 120 * time.Second

// Uma ferramenta exposta por um servidor MCP.
Remote_Tool :: struct {
    name:        string, // nome no servidor
    description: string,
    // `inputSchema` re-serializado: é exatamente o `parameters_json` que o
    // provedor espera no formato OpenAI.
    schema_json: string,
}

// Transporte usado para falar com o servidor.
Transport :: enum {
    Stdio,           // processo filho, JSON-RPC por linha em stdin/stdout
    Streamable_HTTP, // POST em um único endpoint (JSON ou SSE na resposta)
}

// Uma requisição em voo: quem chamou espera neste semáforo a thread leitora
// depositar a resposta correspondente ao `id`.
Pending :: struct {
    done:  sync.Sema,
    line:  string, // linha JSON-RPC crua (dono: quem espera)
}

// Servidor MCP conectado (stdio ou Streamable HTTP).
Server :: struct {
    name:      string,
    transport: Transport,

    // --- stdio ---
    //
    // O protocolo é serial por linha, mas as chamadas podem vir de várias
    // threads (tools paralelas). Por isso há UMA thread leitora dona do
    // stdout: ela distribui cada resposta para quem espera pelo `id`.
    // Quem não é dono desses campos nunca lê nem escreve `buffer`.
    process:   os.Process,
    // Guardados para reconectar depois de uma queda: sem eles o servidor fica
    // morto até o processo do agente reiniciar.
    command:   []string,
    stdin:     ^os.File, // escreve requisições
    stdout:    ^os.File, // lê respostas (só a thread leitora)
    buffer:    [dynamic]byte, // resto de linha incompleta (só a thread leitora)
    reader:    ^thread.Thread,
    reader_stop: bool, // pede à thread leitora para encerrar
    dead:        bool, // servidor morreu/erro de leitura; acorda todos
    dead_reason: string,

    // Correlação requisição → resposta.
    pending:      map[i64]^Pending,
    pending_lock: sync.Mutex,

    // Serializa escritas no stdin (linhas não podem se intercalar).
    write_lock:   sync.Mutex,
    // Serializa o campo `last_error` (escrito por todas as threads).
    error_lock:   sync.Mutex,
    // Protege `next_id`.
    id_lock:      sync.Mutex,

    // Reconexão: no máximo uma tentativa por janela, para não transformar um
    // servidor permanentemente fora do ar em loop de reconexão.
    reconnect_lock:    sync.Mutex,
    last_reconnect_at: time.Time,

    // Handshake e `tools/list` precisam ser exclusivos: um `initialize`
    // concorrente com outra requisição confunde o servidor.
    control_lock: sync.Mutex,

    // --- Streamable HTTP ---
    url:        string,
    session_id: string, // `Mcp-Session-Id` devolvido no initialize
    bearer:     string, // token opcional (`Authorization: Bearer ...`)

    // --- OAuth 2.1 (quando o servidor exige) ---
    oauth:               bool, // tenta autorizar em caso de 401/403
    oauth_client_id:     string, // client pré-registrado (servidores sem DCR)
    oauth_client_secret: string,
    authorize_attempted: bool, // evita abrir o navegador em laço
    oauth_tokens:        OAuth_Tokens,

    next_id:   i64,
    tools:     [dynamic]Remote_Tool,
    last_error: string,
    alive:     bool,
}

// --- ciclo de vida ---

// Sobe o processo (transporte stdio) e faz o handshake.
// `command` é o argv completo.
server_start :: proc(name: string, command: []string) -> (s: ^Server, ok: bool) {
    if len(command) == 0 do return nil, false

    s = new(Server)
    s.name = strings.clone(name)
    s.command = make([]string, len(command))
    for c, i in command do s.command[i] = strings.clone(c)
    s.transport = .Stdio
    s.tools = make([dynamic]Remote_Tool)
    s.buffer = make([dynamic]byte)
    s.pending = make(map[i64]^Pending)
    s.next_id = 1

    // O processo já nasce apontando para `s`: a thread leitora recebe `s` e
    // nunca um endereço temporário (foi o que travou a primeira versão da
    // reconexão).
    if !stdio_spawn(s) {
        server_destroy(s)
        return nil, false
    }

    s.alive = true
    if !server_initialize(s) {
        server_stop(s)
        return nil, false
    }
    return s, true
}

// Abre pipes, sobe o processo e a thread leitora para `s`. Não faz handshake:
// usado tanto pelo `server_start` quanto pela reconexão.
@(private="file")
stdio_spawn :: proc(s: ^Server) -> bool {
    in_r, in_w, p_err := os.pipe()
    if p_err != nil do return false

    out_r, out_w, p_err2 := os.pipe()
    if p_err2 != nil {
        os.close(in_r); os.close(in_w)
        return false
    }

    desc := os.Process_Desc {
        command = s.command,
        stdin   = in_r,
        stdout  = out_w,
        // stderr herda o terminal: mensagens do servidor aparecem para o
        // usuário e nunca corrompem o canal JSON-RPC.
        stderr  = nil,
    }

    proc_handle, start_err := os.process_start(desc)
    // O filho ficou com as suas cópias; o pai fecha as pontas que não usa.
    os.close(in_r)
    os.close(out_w)

    if start_err != nil {
        os.close(in_w)
        os.close(out_r)
        return false
    }

    s.process = proc_handle
    s.stdin = in_w
    s.stdout = out_r
    s.reader_stop = false
    s.dead = false

    // A thread leitora precisa existir antes de qualquer requisição: é ela que
    // entrega as respostas (e libera as threads que esperam).
    s.reader = thread.create(reader_loop)
    s.reader.data = s
    thread.start(s.reader)
    return true
}

@(private)
server_stop :: proc(s: ^Server) {
    if s == nil do return
    s.alive = false

    // Encerra a thread leitora (só existe no transporte stdio). Fechar o
    // stdout a acorda se ela estiver dormindo esperando dados.
    if s.reader != nil {
        s.reader_stop = true
        if s.stdout != nil {
            os.close(s.stdout)
            s.stdout = nil
        }
        thread.join(s.reader)
        thread.destroy(s.reader)
        s.reader = nil
    }

    if s.transport == .Streamable_HTTP {
        http_end_session(s)
        return
    }

    // Fechar o stdin sinaliza EOF: servidores bem comportados saem sozinhos.
    if s.stdin != nil {
        os.close(s.stdin)
        s.stdin = nil
    }
    if s.process.pid != 0 {
        _ = os.process_kill(s.process)
        _, _ = os.process_wait(s.process)
        s.process = {}
    }
}

server_destroy :: proc(s: ^Server) {
    if s == nil do return
    server_stop(s)
    delete(s.name)
    delete(s.buffer)
    if len(s.url) > 0 do delete(s.url)
    oauth_tokens_destroy(&s.oauth_tokens)
    if len(s.session_id) > 0 do delete(s.session_id)
    if len(s.bearer) > 0 do delete(s.bearer)
    if len(s.oauth_client_id) > 0 do delete(s.oauth_client_id)
    if len(s.oauth_client_secret) > 0 do delete(s.oauth_client_secret)
    for t in s.tools {
        delete(t.name)
        delete(t.description)
        delete(t.schema_json)
    }
    for c in s.command do delete(c)
    delete(s.command)
    delete(s.tools)
    if len(s.last_error) > 0 do delete(s.last_error)
    // `dead_reason` NÃO é liberada: ver a nota em `mark_dead`.
    for _, pending in s.pending {
        if len(pending.line) > 0 do delete(pending.line)
    }
    delete(s.pending)
    free(s)
}

// Registra o motivo da última falha, com exclusão mútua: em tools paralelas
// várias threads leem e escrevem este campo.
@(private="file")
set_error :: proc(s: ^Server, msg: string) {
    sync.mutex_lock(&s.error_lock)
    if len(s.last_error) > 0 do delete(s.last_error)
    s.last_error = strings.clone(msg)
    sync.mutex_unlock(&s.error_lock)
}

// Compat com o nome antigo.
@(private)
server_set_error :: proc(s: ^Server, msg: string) {
    set_error(s, msg)
}

// Último erro do servidor (cópia: quem chama libera). Só leitura.
server_last_error :: proc(s: ^Server) -> string {
    if s == nil do return ""
    sync.mutex_lock(&s.error_lock)
    defer sync.mutex_unlock(&s.error_lock)
    return len(s.last_error) > 0 ? strings.clone(s.last_error) : ""
}

// Quanto tempo o leitor dorme antes de reavaliar `reader_stop`.
READER_WAIT :: 200 // ms

// Espera o pipe ter dados (ou EOF) sem gastar CPU. `timeout_ms` limita a
// espera para que `reader_stop` seja observado. Faz polling porque o core:os
// não expõe leitura com timeout; o custo é zero quando há dados.
@(private="file")
wait_readable :: proc(s: ^Server, timeout_ms: i32) -> (ready: bool, err: os.Error) {
    if s.stdout == nil do return false, nil
    fd := linux.Fd(os.fd(s.stdout))
    fds := []linux.Poll_Fd{ {fd = fd, events = {.IN, .HUP}} }
    n, errno := linux.poll(fds, timeout_ms)
    for errno == .EINTR {
        n, errno = linux.poll(fds, timeout_ms)
    }
    if errno != nil do return false, os.General_Error.Invalid_File
    if n <= 0 do return false, nil // tempo limite: sem dados ainda
    events := fds[0].revents
    if events >= {.IN} do return true, nil
    if events >= {.HUP} do return false, os.General_Error.Broken_Pipe
    return false, nil
}

// --- thread leitora (transporte stdio) ---
//
// Dona exclusiva de `stdout` e `buffer`. Lê linhas, casa respostas pelo `id`
// e acorda a thread que espera. Notificações e requisições do servidor são
// tratadas aqui mesmo.

@(private="file")
reader_loop :: proc(t: ^thread.Thread) {
    s := cast(^Server)t.data

    for {
        if s.reader_stop do return

        // Já existe uma linha inteira no buffer?
        line: string
        had_line := false
        if idx := slice_index_byte(s.buffer[:], '\n'); idx >= 0 {
            line = strings.clone(string(s.buffer[:idx]))
            remaining := len(s.buffer) - idx - 1
            if remaining > 0 do copy(s.buffer[:], s.buffer[idx + 1:])
            resize(&s.buffer, remaining)
            had_line = true
        }

        if !had_line {
            // Bloqueia de verdade: `poll` só acorda quando há dados, EOF ou o
            // tempo limite (para checar `reader_stop`). Nada de polling de 2 ms.
            ready, wait_err := wait_readable(s, READER_WAIT)
            if wait_err != nil {
                // O filho fechou a ponta de escrita: EOF definitivo.
                mark_dead(s, "o servidor MCP encerrou a conexão")
                return
            }
            if !ready do continue // tempo limite: volta a checar reader_stop

            tmp: [4096]byte
            n, read_err := os.read(s.stdout, tmp[:])
            if n > 0 do append(&s.buffer, ..tmp[:n])
            if read_err != nil || n == 0 {
                mark_dead(s, "o servidor MCP encerrou a conexão")
                return
            }
            continue
        }

        if len(strings.trim_space(line)) == 0 {
            delete(line)
            continue
        }

        // A linha crua pertence a quem espera pela resposta (é lá que ela será
        // decodificada); aqui só inspecionamos `id`/`method`.
        msg, decoded := rpc_decode(line)
        if !decoded {
            delete(line)
            continue
        }

        if m, is_request := msg.method.?; is_request {
            // Requisição do servidor (sampling/roots): recusa sem travar.
            reply := rpc_encode_error(msg.id, .Method_NotFound, fmt.tprintf("método '%s' não suportado pelo cliente", m))
            write_raw(s, reply)
            delete(reply)
            rpc_message_destroy(&msg)
            delete(line)
            continue
        }

        if id, has_id := msg.id.?; has_id {
            sync.mutex_lock(&s.pending_lock)
            pending := s.pending[id] or_else nil
            if pending != nil do delete_key(&s.pending, id)
            sync.mutex_unlock(&s.pending_lock)

            rpc_message_destroy(&msg)

            if pending == nil {
                // Resposta atrasada de uma requisição já abandonada.
                delete(line)
                continue
            }

            pending.line = line // posse transferida
            sync.sema_post(&pending.done)
            continue
        }

        // Notificação do servidor: nada a fazer.
        rpc_message_destroy(&msg)
        delete(line)
    }
}

// Índice do primeiro `needle` em `data` (-1 se não houver).
@(private="file")
slice_index_byte :: proc(data: []byte, needle: byte) -> int {
    for b, i in data {
        if b == needle do return i
    }
    return -1
}

// Marca o servidor como morto e acorda todos os que esperam por resposta.
@(private="file")
mark_dead :: proc(s: ^Server, reason: string) {
    sync.mutex_lock(&s.error_lock)
    // Não clonar: `mark_dead` roda na THREAD LEITORA e `server_destroy` na
    // principal. Cada thread tem o seu heap no runtime do Odin, então uma
    // string alocada na leitora e liberada na principal é "bad free" — era
    // exatamente o que o leak detector acusava nas 3 suítes de morte de
    // servidor. Os dois chamadores passam literal, cuja vida é estática.
    if len(s.dead_reason) == 0 do s.dead_reason = reason
    s.dead = true
    s.alive = false
    sync.mutex_unlock(&s.error_lock)

    sync.mutex_lock(&s.pending_lock)
    for _, pending in s.pending {
        sync.sema_post(&pending.done)
    }
    clear(&s.pending)
    sync.mutex_unlock(&s.pending_lock)
}

// Escreve uma linha no stdin com exclusão mútua (linhas não podem intercalar).
@(private="file")
write_raw :: proc(s: ^Server, line: string) -> bool {
    if s == nil || s.stdin == nil do return false
    sync.mutex_lock(&s.write_lock)
    defer sync.mutex_unlock(&s.write_lock)

    data := transmute([]byte)line
    written := 0
    for written < len(data) {
        n, err := os.write(s.stdin, data[written:])
        if err != nil || n <= 0 {
            set_error(s, fmt.tprintf("falha ao escrever no servidor (%v)", err))
            return false
        }
        written += n
    }
    return true
}

// Envia uma requisição e devolve o `result`.
//
// Seguro para várias threads no transporte stdio: a requisição é registrada
// numa tabela de pendentes e a thread leitora entrega a resposta do `id`
// correspondente. No transporte HTTP cada chamada já é independente.
@(private="file")
server_request :: proc(s: ^Server, method: string, params: Maybe(json.Value)) -> (result: json.Value, ok: bool) {
    if s == nil || !s.alive do return nil, false

    sync.mutex_lock(&s.id_lock)
    id := s.next_id
    s.next_id += 1
    sync.mutex_unlock(&s.id_lock)

    line, encoded := rpc_encode_request(id, method, params)
    if !encoded {
        set_error(s, "falha ao montar a requisição JSON-RPC")
        return nil, false
    }
    defer delete(line)
    when #config(DEBUG_RPC, false) { fmt.printf("[DBG rpc] id=%d %s\n", id, line) }

    // Streamable HTTP: cada mensagem é um POST, a resposta vem no mesmo ciclo.
    if s.transport == .Streamable_HTTP {
        msg, handled := http_rpc(s, line)
        if !handled do return nil, false
        return finish_response(s, &msg)
    }

    // stdio: registra o pendente ANTES de escrever; a resposta pode chegar
    // antes de voltarmos da escrita.
    pending := new(Pending)
    defer free(pending)

    sync.mutex_lock(&s.pending_lock)
    if s.dead {
        sync.mutex_unlock(&s.pending_lock)
        return nil, false
    }
    s.pending[id] = pending
    sync.mutex_unlock(&s.pending_lock)

    if !write_raw(s, line) {
        sync.mutex_lock(&s.pending_lock)
        delete_key(&s.pending, id)
        sync.mutex_unlock(&s.pending_lock)
        return nil, false
    }

    if !sync.sema_wait_with_timeout(&pending.done, REQUEST_TIMEOUT) {
        sync.mutex_lock(&s.pending_lock)
        delete_key(&s.pending, id)
        sync.mutex_unlock(&s.pending_lock)
        set_error(s, "tempo esgotado esperando resposta do servidor MCP")
        return nil, false
    }

    // Servidor morreu: acorda sem linha.
    if len(pending.line) == 0 {
        sync.mutex_lock(&s.error_lock)
        reason := len(s.dead_reason) > 0 ? strings.clone(s.dead_reason) : ""
        sync.mutex_unlock(&s.error_lock)
        defer if len(reason) > 0 do delete(reason)
        if len(reason) > 0 {
            set_error(s, reason)
        } else {
            set_error(s, "servidor MCP encerrou a conexão")
        }
        return nil, false
    }

    // A posse da linha continua com o `Pending`: é ele que a libera em
    // `server_destroy` se esta requisição morrer no meio. Liberar aqui também
    // seria double free — o `Pending` ainda referencia o buffer.
    response_line := pending.line

    msg, decoded := rpc_decode(response_line)
    if !decoded {
        set_error(s, "resposta inválida do servidor MCP")
        return nil, false
    }
    return finish_response(s, &msg)
}

// Converte uma mensagem de resposta em `result`, registrando erros do servidor.
@(private="file")
finish_response :: proc(s: ^Server, msg: ^RPC_Message) -> (result: json.Value, ok: bool) {
    if err_value, has_error := msg.error.?; has_error {
        set_error(s, fmt.tprintf("erro do servidor: %s (código %d)", err_value.message, err_value.code))
        rpc_message_destroy(msg)
        return nil, false
    }

    result, _ = msg.result.?
    // `msg` deixa de ser dono do resultado a partir daqui.
    msg.result = nil
    rpc_message_destroy(msg)
    return result, true
}

// Envia uma notificação (sem `id`), por qualquer transporte.
@(private="file")
server_send_notification :: proc(s: ^Server, line: string) -> bool {
    if s == nil || !s.alive do return false
    if s.transport == .Streamable_HTTP do return http_notify(s, line)
    return write_raw(s, line)
}

// Handshake: `initialize` + `notifications/initialized`.
@(private)
server_initialize :: proc(s: ^Server) -> bool {
    // Toda string aqui é clonada: o map é destruído depois e `delete` em
    // literal de string derruba o processo.
    capabilities := make(json.Object)
    client_info := make(json.Object)
    client_info[strings.clone("name")] = json.String(strings.clone("agnt"))
    client_info[strings.clone("version")] = json.String(strings.clone("0.1"))
    client_info = client_info

    params := make(json.Object)
    params[strings.clone("protocolVersion")] = json.String(strings.clone(PROTOCOL_VERSION))
    params[strings.clone("capabilities")] = json.Value(capabilities)
    params[strings.clone("clientInfo")] = json.Value(client_info)

    result, ok := server_request(s, "initialize", params)
    // Os params foram serializados: liberar agora (o map e os valores).
    value_destroy(json.Value(params))
    if !ok do return false
    value_destroy(result)

    note, encoded := rpc_encode_notification("notifications/initialized", nil)
    if !encoded do return false
    defer delete(note)
    return server_send_notification(s, note)
}

// Descarta a lista de tools e busca de novo. Usado na reconexão: o servidor
// pode ter subido com outra versão/allowlist.
@(private="file")
mcp_refresh_tools :: proc(s: ^Server) -> bool {
    for t in s.tools {
        delete(t.name)
        delete(t.description)
        delete(t.schema_json)
    }
    clear(&s.tools)
    return server_list_tools(s)
}

// `tools/list`, seguindo paginação por `nextCursor`.
server_list_tools :: proc(s: ^Server) -> bool {
    cursor: Maybe(json.Value)

    for {
        params := cursor
        result, ok := server_request(s, "tools/list", params)
        if !ok do return false

        obj, is_obj := result.(json.Object)
        if !is_obj {
            value_destroy(result)
            set_error(s, "resposta de tools/list sem objeto")
            return false
        }

        if tools_value, has_tools := obj["tools"]; has_tools {
            if tools, is_array := tools_value.(json.Array); is_array {
                for tool in tools {
                    if remote, remote_ok := remote_tool_from(tool); remote_ok {
                        append(&s.tools, remote)
                    }
                }
            }
        }

        next: Maybe(json.Value)
        if next_value, has_next := obj["nextCursor"]; has_next {
            if c, is_str := next_value.(json.String); is_str && len(c) > 0 {
                next = json.Value(strings.clone(c))
            }
        }
        value_destroy(result)

        if c, has := next.?; has {
            cursor = c
        } else {
            break
        }
    }
    return true
}

// Converte um item de `tools/list` em `Remote_Tool` (tudo clonado).
@(private="file")
remote_tool_from :: proc(tool: json.Value) -> (out: Remote_Tool, ok: bool) {
    obj, is_obj := tool.(json.Object)
    if !is_obj do return {}, false

    if name_value, has_name := obj["name"]; has_name {
        if name, is_str := name_value.(json.String); is_str {
            out.name = strings.clone(name)
        }
    }
    if len(out.name) == 0 do return {}, false

    if desc_value, has_desc := obj["description"]; has_desc {
        if desc, is_str := desc_value.(json.String); is_str {
            out.description = strings.clone(desc)
        }
    }
    if len(out.description) == 0 {
        out.description = fmt.aprintf("Ferramenta remota '%s' do servidor MCP.", out.name)
    }

    // O schema é reaproveitado como texto: o provedor só repassa ao modelo.
    if schema_value, has_schema := obj["inputSchema"]; has_schema {
        if data, marshal_err := json.marshal(schema_value); marshal_err == nil {
            out.schema_json = string(data)
        }
    }
    if len(out.schema_json) == 0 {
        out.schema_json = strings.clone(`{"type":"object","properties":{}}`)
    }

    return out, true
}

// `tools/call`: devolve o texto concatenado dos blocos de conteúdo.
// Tenta reviver um servidor stdio morto. Retorna true se a reconexão deu certo.
// Limitada a uma tentativa por janela de `RECONNECT_COOLDOWN`: se o servidor
// está fora do ar de verdade, insistir a cada tool só gasta tempo.
RECONNECT_COOLDOWN :: 30 * time.Second

@(private="file")
server_reconnect :: proc(s: ^Server) -> bool {
    if s == nil || s.transport != .Stdio || len(s.command) == 0 do return false

    sync.mutex_lock(&s.reconnect_lock)
    defer sync.mutex_unlock(&s.reconnect_lock)

    if time.diff(s.last_reconnect_at, time.now()) < RECONNECT_COOLDOWN {
        return false
    }
    s.last_reconnect_at = time.now()

    fmt.printf("[MCP] tentando reconectar '%s'...\n", s.name)

    // Fecha o que sobrou da sessão anterior (processo, pipes, thread leitora e
    // pendentes que ficaram esperando).
    server_stop(s)

    // Nada de struct temporária: o estado é reconstruído em `s`, para que a
    // nova thread leitora aponte para o endereço que os chamadores já usam.
    if !stdio_spawn(s) {
        fmt.printf("[MCP] reconexão de '%s' falhou\n", s.name)
        return false
    }
    s.alive = true

    if !server_initialize(s) {
        fmt.printf("[MCP] reconexão de '%s' falhou no handshake\n", s.name)
        server_stop(s)
        return false
    }
    s.dead = false

    // Os tools remotos podem ter mudado entre as duas sessões.
    if mcp_refresh_tools(s) {
        fmt.printf("[MCP] '%s' reconectado\n", s.name)
        return true
    }

    fmt.printf("[MCP] '%s' reconectado, mas tools/list falhou\n", s.name)
    return true
}

server_call_tool :: proc(s: ^Server, tool_name: string, args_json: string) -> (text: string, is_error: bool, ok: bool) {
    // `arguments` precisa ser objeto JSON; se o modelo mandou lixo, envia {}.
    arg_object := make(json.Object)
    arguments := json.Value(arg_object)
    parsed: json.Value
    if json.unmarshal(transmute([]byte)args_json, &parsed) == nil {
        if _, is_obj := parsed.(json.Object); is_obj {
            arguments = parsed
        } else {
            value_destroy(parsed)
        }
    }

    params := make(json.Object)
    params[strings.clone("name")] = json.String(strings.clone(tool_name))
    params[strings.clone("arguments")] = arguments

    result, call_ok := server_request(s, "tools/call", params)

    // Servidor caiu: uma tentativa de reconexão antes de devolver erro. As
    // outras tools do turno seguem funcionando normalmente.
    if !call_ok && s.dead && server_reconnect(s) {
        result, call_ok = server_request(s, "tools/call", params)
    }

    if !call_ok {
        value_destroy(json.Value(params))
        return "", false, false
    }

    body, failed, has_text := extract_call_text(result)
    value_destroy(result)
    // `params["arguments"]` pode ser o `parsed` do modelo ou o objeto vazio.
    value_destroy(json.Value(params))

    if !has_text do return "", failed, false
    return body, failed, true
}

// --- Proteção contra SIGPIPE ---

// Ignora SIGPIPE no processo.
//
// Sem isso, escrever no stdin de um servidor que já morreu mata o agente
// inteiro (saída 141) em vez de devolver um erro de tool. Chamado uma vez na
// inicialização do cliente MCP.
ignore_sigpipe :: proc() {
    _ = posix.sigignore(.SIGPIPE)
}
