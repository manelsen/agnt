package mcp

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

import "../../agnt_util"

// --- Transporte Streamable HTTP ---
//
// Um único endpoint recebe POST com uma mensagem JSON-RPC. A resposta pode ser:
//
//   * `application/json`       — um objeto JSON-RPC;
//   * `text/event-stream`      — um ou mais eventos SSE com JSON-RPC dentro.
//
// O servidor pode emitir um `Mcp-Session-Id` na resposta do initialize; a
// partir daí o cliente precisa reenviar esse header em todas as requisições.
//
// `curl` é usado como em todo o projeto: sem dependência HTTP no build.

HTTP_TIMEOUT :: "60"

// Resposta crua de uma chamada HTTP.
Http_Response :: struct {
    status:  int,
    headers: map[string]string, // nomes em minúsculas
    body:    string,
}

http_response_destroy :: proc(r: ^Http_Response) {
    for name, value in r.headers {
        delete(name)
        delete(value)
    }
    delete(r.headers)
    delete(r.body)
}

http_header :: proc(r: ^Http_Response, name: string) -> string {
    return r.headers[name] or_else ""
}

// Executa um POST e devolve status, headers e corpo.
//
// `--dump-header` grava os headers em arquivo (o `Mcp-Session-Id` vem daí) e
// `-w` acrescenta o status ao final do corpo, para distinguir erro HTTP de
// corpo vazio — o mesmo padrão usado no provedor.
http_post :: proc(url: string, body: string, bearer: string, session_id: string, extra_headers: []string) -> (resp: Http_Response, ok: bool) {
    tmp_dir, dir_err := os.temp_directory(context.allocator)
    if dir_err != nil do return {}, false
    defer delete(tmp_dir)

    stamp := time.now()._nsec
    payload_name := fmt.tprintf("agnt_mcp_%d.json", stamp)
    headers_name := fmt.tprintf("agnt_mcp_%d.hdr", stamp)

    payload_path, _ := filepath.join({tmp_dir, payload_name}, context.allocator)
    defer delete(payload_path)
    headers_path, _ := filepath.join({tmp_dir, headers_name}, context.allocator)
    defer delete(headers_path)

    if err := os.write_entire_file(payload_path, body); err != nil {
        return {}, false
    }
    defer os.remove(payload_path)
    defer os.remove(headers_path)

    cmd := make([dynamic]string, context.allocator)
    defer delete(cmd)
    append(&cmd, "curl", "-sS", "--max-time", HTTP_TIMEOUT,
        "-X", "POST", url,
        "-H", "Content-Type: application/json",
        // Streamable HTTP exige declarar o que se aceita na resposta.
        "-H", "Accept: application/json, text/event-stream",
        "-D", headers_path,
        "--data-binary", fmt.tprintf("@%s", payload_path),
        "-w", "\n%{http_code}")

    if len(session_id) > 0 {
        append(&cmd, "-H", fmt.aprintf("Mcp-Session-Id: %s", session_id))
    }
    if len(bearer) > 0 {
        append(&cmd, "-H", fmt.aprintf("Authorization: Bearer %s", bearer))
    }
    for header in extra_headers {
        append(&cmd, "-H", header)
    }

    state, stdout, stderr, exec_err := os.process_exec(os.Process_Desc{command = cmd[:]}, context.allocator)
    if exec_err != nil {
        fmt.printf("[MCP] falha ao executar curl: %v\n", exec_err)
        return {}, false
    }
    defer delete(stdout)
    defer delete(stderr)

    if state.exit_code != 0 {
        detail := strings.trim_space(string(stderr))
        if len(detail) > 200 do detail = detail[:200]
        fmt.printf("[MCP] falha de rede em %s (curl %d): %s\n", url, state.exit_code, detail)
        return {}, false
    }

    raw := string(stdout)
    resp.status = 0
    if nl := strings.last_index_byte(raw, '\n'); nl >= 0 {
        if code, parsed := strconv.parse_int(strings.trim_space(raw[nl + 1:])); parsed {
            resp.status = code
            raw = raw[:nl]
        }
    }
    resp.body = strings.clone(raw)
    resp.headers = read_headers(headers_path)

    return resp, true
}

// Lê o arquivo do `--dump-header`. Guarda o último valor de cada header
// (blocos de redirect repetem nomes) e normaliza o nome para minúsculas.
read_headers :: proc(path: string) -> map[string]string {
    headers := make(map[string]string)

    data, err := os.read_entire_file(path, context.allocator)
    if err != nil do return headers
    defer delete(data)

    text := string(data)
    for line in strings.split_lines_iterator(&text) {
        colon := strings.index_byte(line, ':')
        if colon <= 0 do continue

        name := strings.to_lower(strings.trim_space(line[:colon]))
        value := strings.trim_space(line[colon + 1:])
        if len(name) == 0 do continue

        if existing, has := headers[name]; has {
            delete(existing)
        } else {
            name = strings.clone(name)
        }
        headers[name] = strings.clone(value)
    }
    return headers
}

// --- SSE da resposta ---
//
// Diferente do streaming do provedor (onde importa o texto), aqui importam as
// mensagens JSON-RPC inteiras que vêm em `data:`.
sse_data_events :: proc(body: string, allocator := context.allocator) -> (events: []string, ok: bool) {
    out := make([dynamic]string, allocator)

    rest := body
    for {
        sep := strings.index(rest, "\n\n")
        block := sep >= 0 ? rest[:sep] : rest
        if sep >= 0 {
            rest = rest[sep + 2:]
        } else {
            rest = ""
        }

        block_copy := block
        for line in strings.split_lines_iterator(&block_copy) {
            if !strings.has_prefix(line, "data:") do continue
            payload := strings.trim_space(line[len("data:"):])
            if len(payload) == 0 do continue
            append(&out, strings.clone(payload, allocator))
        }

        if sep < 0 do break
    }

    if len(out) == 0 {
        delete(out)
        return nil, false
    }
    return out[:], true
}

// Envia uma notificação: o servidor responde 202 vazio, sem corpo JSON-RPC.
http_notify :: proc(s: ^Server, line: string) -> bool {
    resp, sent := http_post(s.url, line, s.bearer, s.session_id, nil)
    if !sent do return false
    defer http_response_destroy(&resp)
    if resp.status >= 400 {
        server_set_error(s, fmt.tprintf("HTTP %d ao notificar o servidor", resp.status))
        return false
    }
    return true
}

// Envia uma mensagem JSON-RPC e devolve a resposta correspondente.
http_rpc  :: proc(s: ^Server, line: string) -> (msg: RPC_Message, ok: bool) {
    resp, sent := http_post(s.url, line, s.bearer, s.session_id, nil)
    if !sent {
        server_set_error(s, fmt.tprintf("falha de rede ao chamar %s", s.url))
        return {}, false
    }
    defer http_response_destroy(&resp)

    if resp.status == 401 || resp.status == 403 {
        server_set_error(s, fmt.tprintf("HTTP %d — o servidor exige autenticação (configure 'bearer' ou use a variante stdio)", resp.status))
        fmt.printf("[MCP] HTTP %d em %s\n", resp.status, s.url)
        return {}, false
    }
    if resp.status >= 400 {
        detail := strings.trim_space(resp.body)
        if len(detail) > 300 do detail = detail[:300]
        server_set_error(s, fmt.tprintf("HTTP %d do servidor: %s", resp.status, detail))
        return {}, false
    }

    // Sessão emitida agora? Vale para as próximas requisições.
    if id := http_header(&resp, "mcp-session-id"); len(id) > 0 {
        if len(s.session_id) > 0 do delete(s.session_id)
        s.session_id = strings.clone(id)
    }

    content_type := http_header(&resp, "content-type")

    if strings.contains(content_type, "text/event-stream") {
        events, parsed := sse_data_events(resp.body)
        if !parsed {
            server_set_error(s, "resposta SSE sem eventos 'data:'")
            return {}, false
        }
        defer {
            for event in events do delete(event)
            delete(events)
        }

        // Pode haver notificações e progresso antes da resposta final:
        // a primeira mensagem com `id` é a nossa.
        for event in events {
            candidate, decoded := rpc_decode(event)
            if !decoded do continue
            if _, has_id := candidate.id.?; !has_id {
                rpc_message_destroy(&candidate)
                continue
            }
            return candidate, true
        }
        server_set_error(s, "nenhuma resposta JSON-RPC nos eventos SSE")
        return {}, false
    }

    candidate, decoded := rpc_decode(resp.body)
    if !decoded {
        preview := resp.body
        if len(preview) > 200 do preview = preview[:200]
        server_set_error(s, fmt.tprintf("resposta não é JSON-RPC válido: %s", preview))
        return {}, false
    }
    return candidate, true
}

// Conecta em um servidor Streamable HTTP. `bearer` é opcional.
server_start_http :: proc(name: string, url: string, bearer: string = "") -> (s: ^Server, ok: bool) {
    if len(url) == 0 do return nil, false

    s = new(Server)
    s.name = strings.clone(name)
    s.transport = .Streamable_HTTP
    s.url = strings.clone(url)
    if len(bearer) > 0 do s.bearer = strings.clone(bearer)
    s.tools = make([dynamic]Remote_Tool)
    s.alive = true
    s.next_id = 1

    if !server_initialize(s) {
        server_destroy(s)
        return nil, false
    }
    return s, true
}

// Encerra a sessão no servidor (DELETE) — melhor esforço.
http_end_session :: proc(s: ^Server) {
    if s == nil || s.transport != .Streamable_HTTP do return
    if len(s.session_id) == 0 do return

    cmd := make([dynamic]string, context.allocator)
    defer delete(cmd)
    append(&cmd, "curl", "-sS", "-X", "DELETE", s.url, "--max-time", "10",
        "-H", fmt.aprintf("Mcp-Session-Id: %s", s.session_id))
    if len(s.bearer) > 0 {
        append(&cmd, "-H", fmt.aprintf("Authorization: Bearer %s", s.bearer))
    }

    state, out, errout, exec_err := os.process_exec(os.Process_Desc{command = cmd[:]}, context.allocator)
    delete(out)
    delete(errout)
    _ = state
    _ = exec_err
}
