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

// Descreve uma requisição HTTP feita via `curl`.
Http_Request :: struct {
    method:            string, // "GET", "POST", ...
    url:               string,
    body:              string, // ignorado em GET/HEAD; enviado byte a byte
    content_type:      string, // padrão: application/json
    accept:            string, // padrão: application/json, text/event-stream
    bearer:            string,
    session_id:        string,
    extra_headers:     []string,
    follow_redirects:  bool,
    max_time:          string, // padrão: HTTP_TIMEOUT
}

// Executa a requisição e devolve status, headers e corpo.
//
// `--dump-header` grava os headers em arquivo (é daí que vêm `Mcp-Session-Id`
// e `Location`/`WWW-Authenticate`) e `-w` acrescenta o status ao final do
// corpo, para distinguir erro HTTP de corpo vazio — mesmo padrão do provedor.
http_request :: proc(req: Http_Request) -> (resp: Http_Response, ok: bool) {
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

    with_body := req.method != "GET" && req.method != "HEAD"
    // Atenção: `defer` no Odin pertence ao bloco onde aparece, não à função.
    // Estes dois precisam viver até o fim de `http_request`.
    defer os.remove(headers_path)
    defer if with_body { os.remove(payload_path) }

    if with_body {
        if err := os.write_entire_file(payload_path, req.body); err != nil {
            return {}, false
        }
    }

    timeout := len(req.max_time) > 0 ? req.max_time : HTTP_TIMEOUT
    accept := len(req.accept) > 0 ? req.accept : "application/json, text/event-stream"
    content_type := len(req.content_type) > 0 ? req.content_type : "application/json"

    cmd := make([dynamic]string, context.allocator)
    defer delete(cmd)
    append(&cmd, "curl", "-sS", "--max-time", timeout, "-X", req.method, req.url,
        "-H", fmt.tprintf("Accept: %s", accept),
        "-D", headers_path,
        "-w", "\n%{http_code}")

    if with_body {
        append(&cmd, "-H", fmt.tprintf("Content-Type: %s", content_type),
            "--data-binary", fmt.tprintf("@%s", payload_path))
    }
    if req.follow_redirects do append(&cmd, "-L")
    if len(req.session_id) > 0 {
        append(&cmd, "-H", fmt.aprintf("Mcp-Session-Id: %s", req.session_id))
    }
    if len(req.bearer) > 0 {
        append(&cmd, "-H", fmt.aprintf("Authorization: Bearer %s", req.bearer))
    }
    for header in req.extra_headers {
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
        fmt.printf("[MCP] falha de rede em %s (curl %d): %s\n", req.url, state.exit_code, detail)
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

// Token de acesso válido, renovando por refresh quando estiver expirando.
current_bearer :: proc(s: ^Server) -> string {
    if len(s.bearer) > 0 do return s.bearer
    if !s.oauth do return ""
    if oauth_valid_access_token(s.name, &s.oauth_tokens) do return s.oauth_tokens.access_token
    return ""
}

// Atalho: POST JSON no servidor MCP.
http_post :: proc(url: string, body: string, bearer: string, session_id: string, extra_headers: []string) -> (resp: Http_Response, ok: bool) {
    return http_request(Http_Request {
        method       = "POST",
        url          = url,
        body         = body,
        bearer       = bearer,
        session_id   = session_id,
        extra_headers = extra_headers,
    })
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
    resp, sent := http_post(s.url, line, current_bearer(s), s.session_id, nil)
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
    resp, sent := http_post(s.url, line, current_bearer(s), s.session_id, nil)
    if !sent {
        server_set_error(s, fmt.tprintf("falha de rede ao chamar %s", s.url))
        return {}, false
    }
    // Um único `defer`: em Odin ele pertence ao bloco, então repeti-lo dentro
    // de um `if` destruiria a resposta nova (use-after-free).
    defer http_response_destroy(&resp)

    // 401/403: uma tentativa de autorização interativa por chamada.
    if (resp.status == 401 || resp.status == 403) && s.oauth && authorize_once(s) {
        http_response_destroy(&resp)
        resp, sent = http_post(s.url, line, current_bearer(s), s.session_id, nil)
        if !sent {
            server_set_error(s, fmt.tprintf("falha de rede ao chamar %s", s.url))
            return {}, false
        }
    }

    if resp.status == 401 || resp.status == 403 {
        server_set_error(s, fmt.tprintf("HTTP %d — autenticação recusada (verifique 'bearer'/'oauth' e o escopo)", resp.status))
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

    return parse_rpc_payload(s, &resp)
}

// Interpreta o corpo da resposta, seja JSON puro ou SSE.
parse_rpc_payload :: proc(s: ^Server, resp: ^Http_Response) -> (msg: RPC_Message, ok: bool) {
    if strings.contains(http_header(resp, "content-type"), "text/event-stream") {
        return parse_sse_rpc(s, resp.body)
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

// Extrai a mensagem JSON-RPC (a que tem `id`) dos eventos SSE.
parse_sse_rpc :: proc(s: ^Server, body: string) -> (msg: RPC_Message, ok: bool) {
    events, parsed := sse_data_events(body)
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

// Reação a um 401/403, uma única vez por servidor: primeiro tenta renovar com
// o refresh token (não abre navegador); só então pede autorização ao usuário.
authorize_once :: proc(s: ^Server) -> bool {
    if s.authorize_attempted do return false
    s.authorize_attempted = true

    if len(s.oauth_tokens.refresh_token) > 0 {
        if oauth_refresh(s.name, &s.oauth_tokens) do return true
    }

    fmt.printf("[MCP] '%s' exige autorização OAuth 2.1; abrindo o navegador...\n", s.name)
    tokens, ok := oauth_authorize(s.name, s.url, s.oauth_client_id, s.oauth_client_secret)
    if !ok do return false

    oauth_tokens_destroy(&s.oauth_tokens)
    s.oauth_tokens = tokens
    return true
}

// Opções do transporte HTTP (Odin não tem argumentos nomeados na chamada).
Http_Options :: struct {
    bearer:        string,
    oauth:         bool,
    client_id:     string,
    client_secret: string,
}

// Conecta em um servidor Streamable HTTP.
//
// Com `oauth`, usa tokens previamente salvos em `oauth.json` e, se o servidor
// devolver 401/403 no handshake, dispara a autorização interativa.
server_start_http :: proc(name: string, url: string, opts: Http_Options = {}) -> (s: ^Server, ok: bool) {
    if len(url) == 0 do return nil, false

    s = new(Server)
    s.name = strings.clone(name)
    s.transport = .Streamable_HTTP
    s.url = strings.clone(url)
    if len(opts.bearer) > 0 do s.bearer = strings.clone(opts.bearer)
    s.oauth = opts.oauth
    s.oauth_client_id = strings.clone(opts.client_id)
    s.oauth_client_secret = strings.clone(opts.client_secret)
    s.tools = make([dynamic]Remote_Tool)
    s.alive = true
    s.next_id = 1

    if s.oauth {
        // Credenciais salvas primeiro; se o cliente foi registrado antes,
        // reaproveitamos client_id/secret em vez de registrar de novo.
        saved, had_saved := load_tokens(name)
        if had_saved {
            s.oauth_tokens = saved
            if !oauth_valid_access_token(name, &s.oauth_tokens) {
                fmt.printf("[MCP] '%s': token salvo inválido/expirado sem refresh; será pedida nova autorização\n", name)
            }
        }
        if len(s.oauth_tokens.client_id) == 0 && len(opts.client_id) > 0 {
            s.oauth_tokens.client_id = strings.clone(opts.client_id)
            if len(opts.client_secret) > 0 do s.oauth_tokens.client_secret = strings.clone(opts.client_secret)
        }
    }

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
