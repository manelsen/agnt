package mcp

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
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

// Servidor MCP conectado (stdio ou Streamable HTTP).
Server :: struct {
    name:      string,
    transport: Transport,

    // --- stdio ---
    process: os.Process,
    stdin:   ^os.File, // escreve requisições
    stdout:  ^os.File, // lê respostas
    buffer:  [dynamic]byte, // resto de linha incompleta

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

    in_r, in_w, p_err := os.pipe()
    if p_err != nil do return nil, false

    out_r, out_w, p_err2 := os.pipe()
    if p_err2 != nil {
        os.close(in_r); os.close(in_w)
        return nil, false
    }

    desc := os.Process_Desc {
        command = command,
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
        return nil, false
    }

    s = new(Server)
    s.name = strings.clone(name)
    s.transport = .Stdio
    s.process = proc_handle
    s.stdin = in_w
    s.stdout = out_r
    s.buffer = make([dynamic]byte)
    s.tools = make([dynamic]Remote_Tool)
    s.alive = true
    s.next_id = 1

    if !server_initialize(s) {
        server_stop(s)
        return nil, false
    }
    return s, true
}

server_stop :: proc(s: ^Server) {
    if s == nil do return
    s.alive = false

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
    if s.stdout != nil {
        os.close(s.stdout)
        s.stdout = nil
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
    delete(s.tools)
    if len(s.last_error) > 0 do delete(s.last_error)
    free(s)
}

server_set_error :: proc(s: ^Server, msg: string) {
    if len(s.last_error) > 0 do delete(s.last_error)
    s.last_error = strings.clone(msg)
}

// Escreve uma linha no stdin do servidor.
server_write :: proc(s: ^Server, line: string) -> bool {
    if s == nil || s.stdin == nil do return false
    data := transmute([]byte)line
    written := 0
    for written < len(data) {
        n, err := os.write(s.stdin, data[written:])
        if err != nil || n <= 0 {
            server_set_error(s, fmt.tprintf("falha ao escrever no servidor (%v)", err))
            return false
        }
        written += n
    }
    return true
}

// Lê uma linha completa do stdout, esperando até `timeout`.
//
// Fim de arquivo (servidor morreu) NÃO é "ainda não há dados": `read` devolve
// 0 para sempre e o laço giraria eternamente. Por isso um read com 0 bytes
// encerra a leitura com erro.
server_read_line :: proc(s: ^Server, timeout: time.Duration) -> (line: string, ok: bool) {
    deadline := time.now()
    tmp: [4096]byte

    for {
        // Já existe uma linha completa no buffer?
        if idx := index_byte_slice(s.buffer[:], '\n'); idx >= 0 {
            line = strings.clone(string(s.buffer[:idx]))
            remaining := len(s.buffer) - idx - 1
            if remaining > 0 {
                copy(s.buffer[:], s.buffer[idx+1:])
            }
            resize(&s.buffer, remaining)
            return strings.trim_space(line) != "" ? line : "", true
        }

        has_data, has_err := os.pipe_has_data(s.stdout)
        if has_err != nil {
            // `.Broken_Pipe` = o filho fechou a outra ponta.
            server_set_error(s, fmt.tprintf("servidor MCP encerrou a conexão (%v)", has_err))
            s.alive = false
            return "", false
        }
        if !has_data {
            if time.since(deadline) > timeout {
                server_set_error(s, "tempo esgotado esperando resposta do servidor MCP")
                return "", false
            }
            time.sleep(2 * time.Millisecond)
            continue
        }

        n, read_err := os.read(s.stdout, tmp[:])
        if read_err != nil {
            server_set_error(s, fmt.tprintf("falha ao ler do servidor MCP: %v", read_err))
            s.alive = false
            return "", false
        }
        if n == 0 {
            // EOF: o processo filho encerrou (ou fechou o stdout).
            server_set_error(s, "o servidor MCP encerrou a conexão")
            s.alive = false
            return "", false
        }
        append(&s.buffer, ..tmp[:n])
    }
}

index_byte_slice :: proc(data: []byte, needle: byte) -> int {
    for b, i in data {
        if b == needle do return i
    }
    return -1
}

// Última mensagem de erro (string própria do servidor).
server_last_error :: proc(s: ^Server) -> string {
    if s == nil do return ""
    return s.last_error
}

// --- chamadas ---

// Envia uma requisição e devolve o `result`. Respostas são casadas pelo id;
// notificações e requisições vindas do servidor são descartadas (ou recusadas).
server_request :: proc(s: ^Server, method: string, params: Maybe(json.Value)) -> (result: json.Value, ok: bool) {
    if s == nil || !s.alive do return nil, false

    id := s.next_id
    s.next_id += 1

    line, encoded := rpc_encode_request(id, method, params)
    if !encoded {
        server_set_error(s, "falha ao montar a requisição JSON-RPC")
        return nil, false
    }
    defer delete(line)

    // Streamable HTTP: cada mensagem é um POST, a resposta vem no mesmo ciclo.
    if s.transport == .Streamable_HTTP {
        msg, handled := http_rpc(s, line)
        if !handled do return nil, false
        return finish_response(s, &msg)
    }

    if !server_write(s, line) do return nil, false

    for {
        response_line, read_ok := server_read_line(s, REQUEST_TIMEOUT)
        if !read_ok do return nil, false
        defer delete(response_line)

        if len(response_line) == 0 do continue

        msg, decoded := rpc_decode(response_line)
        if !decoded {
            // Linha que não é JSON-RPC (log perdido no stdout): ignora.
            continue
        }

        // Requisição do servidor para nós: não suportamos sampling/roots.
        if m, is_request := msg.method.?; is_request {
            reply := rpc_encode_error(msg.id, .Method_NotFound, fmt.tprintf("método '%s' não suportado pelo cliente", m))
            server_write(s, reply)
            delete(reply)
            rpc_message_destroy(&msg)
            continue
        }

        // Resposta de outra requisição (não deve acontecer: somos síncronos).
        if rid, has_id := msg.id.?; !has_id || rid != id {
            rpc_message_destroy(&msg)
            continue
        }

        return finish_response(s, &msg)
    }
}

// Converte uma mensagem de resposta em `result`, registrando erros do servidor.
finish_response :: proc(s: ^Server, msg: ^RPC_Message) -> (result: json.Value, ok: bool) {
    if err_value, has_error := msg.error.?; has_error {
        server_set_error(s, fmt.tprintf("erro do servidor: %s (código %d)", err_value.message, err_value.code))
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
server_send_notification :: proc(s: ^Server, line: string) -> bool {
    if s == nil || !s.alive do return false
    if s.transport == .Streamable_HTTP do return http_notify(s, line)
    return server_write(s, line)
}

// Handshake: `initialize` + `notifications/initialized`.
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
            server_set_error(s, "resposta de tools/list sem objeto")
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
