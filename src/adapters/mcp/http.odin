package mcp

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import agnt_util "../../agnt_util"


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

HTTP_TIMEOUT      :: "60" // usado em `max_time` (string, compatível com a config antiga)
HTTP_TIMEOUT_SECONDS :: 60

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
// Antes isto rodava `curl` com dois arquivos temporários (`-D` para os headers,
// `--data-binary @file` para o corpo). Agora a requisição inteira acontece no
// processo: some o arquivo com o corpo (que num servidor MCP pode conter dados
// do usuário) e some o header `Authorization` do argv.
http_request :: proc(req: Http_Request) -> (resp: Http_Response, ok: bool) {
    timeout := HTTP_TIMEOUT_SECONDS
    if len(req.max_time) > 0 {
        if parsed, parse_ok := strconv.parse_int(req.max_time); parse_ok && parsed > 0 {
            timeout = parsed
        }
    }

    headers := make([dynamic]agnt_util.Header, context.allocator)
    defer delete(headers)

    accept := len(req.accept) > 0 ? req.accept : "application/json, text/event-stream"
    append(&headers, agnt_util.Header{"Accept", accept})

    with_body := req.method != "GET" && req.method != "HEAD"
    if with_body {
        content_type := len(req.content_type) > 0 ? req.content_type : "application/json"
        append(&headers, agnt_util.Header{"Content-Type", content_type})
    }
    if len(req.session_id) > 0 {
        append(&headers, agnt_util.Header{"Mcp-Session-Id", req.session_id})
    }
    if len(req.bearer) > 0 {
        append(&headers, agnt_util.Header{"Authorization",
            strings.concatenate({"Bearer ", req.bearer}, context.temp_allocator)})
    }
    for header in req.extra_headers {
        name, value, has_colon := split_header(header)
        if has_colon {
            append(&headers, agnt_util.Header{name, value})
        }
    }

    body := ""
    if with_body do body = req.body

    raw, http_err := agnt_util.http_do({
        method  = req.method,
        url     = req.url,
        body    = body,
        headers = headers[:],
        timeout = time.Duration(timeout) * time.Second,
    }, {no_redirect = !req.follow_redirects})
    defer agnt_util.http_response_destroy(&raw)

    if http_err != .None {
        fmt.printf("[MCP] falha de rede em %s: %v\n", req.url, http_err)
        return {}, false
    }

    resp.status = raw.status
    resp.body = strings.clone(string(raw.body))
    // NÃO liberar `raw.body` aqui: o `defer` acima já chama
    // `http_response_destroy(&raw)`, que faz exatamente isso. Fazer os dois é
    // double free — o leak detector do `odin test` acusava "bad free" em
    // `http_client.odin:75` nas 5 suítes que passam por este caminho.

    // Os headers chegam como lista; o resto do adaptador espera um map com
    // nomes em minúsculas (é assim que `Mcp-Session-Id` e `WWW-Authenticate`
    // são consultados).
    resp.headers = make(map[string]string)
    for h in raw.headers {
        // `to_lower` sem allocator devolve o original quando não há maiúsculas;
        // então clonar SEMPRE e liberar o clone do nome que já estava no map.
        // Antes, a versão sem `has` mantinha o `to_lower` e o vazava na
        // sobrescrita (o leak detector contava até 47 ocorrências de 14 B).
        lowered := strings.to_lower(h.name)
        name := strings.clone(lowered)
        if lowered != h.name do delete(lowered)
        if existing, has := resp.headers[name]; has {
            delete(existing)
            delete(name)
        }
        resp.headers[name] = strings.clone(h.value)
    }

    return resp, true
}

// Separa "Nome: valor" em duas partes.
split_header :: proc(header: string) -> (name: string, value: string, ok: bool) {
    colon := strings.index_byte(header, ':')
    if colon <= 0 do return "", "", false
    return strings.trim_space(header[:colon]), strings.trim_space(header[colon + 1:]), true
}

// Token de acesso válido, renovando por refresh quando estiver expirando.
//
// Devolve SEMPRE uma cópia com o alocador do Server: o chamador libera depois
// do POST. Ler/renovar sob `oauth_lock` impede que dois refreshes concorrentes
// destruam o token que o outro acabou de receber.
server_bearer :: proc(s: ^Server) -> (token: string, ok: bool) {
    if s == nil do return "", false
    if len(s.bearer) > 0 do return strings.clone(s.bearer, s.allocator), true
    if !s.oauth do return "", false

    sync.mutex_lock(&s.oauth_lock)
    defer sync.mutex_unlock(&s.oauth_lock)

    if !oauth_valid_access_token(s.name, &s.oauth_tokens, s.allocator) {
        return "", false
    }
    return strings.clone(s.oauth_tokens.access_token, s.allocator), true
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
    bearer, has_bearer := server_bearer(s)
    defer if has_bearer do delete(bearer, s.allocator)

    resp, sent := http_post(s.url, line, has_bearer ? bearer : "", s.session_id, nil)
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
    bearer, has_bearer := server_bearer(s)
    resp, sent := http_post(s.url, line, has_bearer ? bearer : "", s.session_id, nil)
    if has_bearer do delete(bearer, s.allocator)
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
        retry_bearer, retry_has := server_bearer(s)
        resp, sent = http_post(s.url, line, retry_has ? retry_bearer : "", s.session_id, nil)
        if retry_has do delete(retry_bearer, s.allocator)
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
        if len(s.session_id) > 0 do delete(s.session_id, s.allocator)
        s.session_id = strings.clone(id, s.allocator)
    }

    return parse_rpc_payload(s, &resp)
}

// Interpreta o corpo da resposta, seja JSON puro ou SSE.
parse_rpc_payload :: proc(s: ^Server, resp: ^Http_Response) -> (msg: RPC_Message, ok: bool) {
    if strings.contains(http_header(resp, "content-type"), "text/event-stream") {
        return parse_sse_rpc(s, resp.body)
    }

    candidate, decoded := rpc_decode(resp.body, s.allocator)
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
    events, parsed := sse_data_events(body, s.allocator)
    if !parsed {
        server_set_error(s, "resposta SSE sem eventos 'data:'")
        return {}, false
    }
    defer {
        for event in events do delete(event, s.allocator)
        delete(events, s.allocator)
    }

    // Pode haver notificações e progresso antes da resposta final:
    // a primeira mensagem com `id` é a nossa.
    for event in events {
        candidate, decoded := rpc_decode(event, s.allocator)
        if !decoded do continue
        if _, has_id := candidate.id.?; !has_id {
            rpc_message_destroy(&candidate, s.allocator)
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
    // Ordem fixa: `authorize_lock` e depois `oauth_lock`. `server_bearer` só
    // toma `oauth_lock`, então não há deadlock.
    sync.mutex_lock(&s.authorize_lock)
    defer sync.mutex_unlock(&s.authorize_lock)

    if s.authorize_attempted do return false
    s.authorize_attempted = true

    if len(s.oauth_tokens.refresh_token) > 0 {
        sync.mutex_lock(&s.oauth_lock)
        refreshed := oauth_refresh(s.name, &s.oauth_tokens, s.allocator)
        sync.mutex_unlock(&s.oauth_lock)
        if refreshed do return true
    }

    fmt.printf("[MCP] '%s' exige autorização OAuth 2.1; abrindo o navegador...\n", s.name)
    tokens, ok := oauth_authorize(s.name, s.url, s.oauth_client_id, s.oauth_client_secret, s.allocator)
    if !ok do return false

    sync.mutex_lock(&s.oauth_lock)
    oauth_tokens_destroy(&s.oauth_tokens, s.allocator)
    s.oauth_tokens = tokens
    sync.mutex_unlock(&s.oauth_lock)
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

    // Sem leitora stdio, mas o Server ainda pode ser usado por várias tools.
    // Heap mantém o mesmo contrato thread-safe do transporte stdio.
    allocator := runtime.heap_allocator()
    s = new(Server, allocator)
    s.allocator = allocator
    s.name = strings.clone(name, allocator)
    s.transport = .Streamable_HTTP
    s.url = strings.clone(url, allocator)
    if len(opts.bearer) > 0 do s.bearer = strings.clone(opts.bearer, allocator)
    s.oauth = opts.oauth
    s.oauth_client_id = strings.clone(opts.client_id, allocator)
    s.oauth_client_secret = strings.clone(opts.client_secret, allocator)
    s.tools = make([dynamic]Remote_Tool, allocator)
    s.alive = true
    s.next_id = 1

    if s.oauth {
        // Credenciais salvas primeiro; se o cliente foi registrado antes,
        // reaproveitamos client_id/secret em vez de registrar de novo.
        saved, had_saved := load_tokens(name, allocator)
        if had_saved {
            s.oauth_tokens = saved
            sync.mutex_lock(&s.oauth_lock)
            invalid := !oauth_valid_access_token(name, &s.oauth_tokens, allocator)
            sync.mutex_unlock(&s.oauth_lock)
            if invalid {
                fmt.printf("[MCP] '%s': token salvo inválido/expirado sem refresh; será pedida nova autorização\n", name)
            }
        }
        if len(s.oauth_tokens.client_id) == 0 && len(opts.client_id) > 0 {
            s.oauth_tokens.client_id = strings.clone(opts.client_id, allocator)
            if len(opts.client_secret) > 0 do s.oauth_tokens.client_secret = strings.clone(opts.client_secret, allocator)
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
    session_header := fmt.aprintf("Mcp-Session-Id: %s", s.session_id)
    defer delete(session_header)
    append(&cmd, "curl", "-sS", "-X", "DELETE", s.url, "--max-time", "10",
        "-H", session_header)
    auth_header: string
    if len(s.bearer) > 0 {
        auth_header = fmt.aprintf("Authorization: Bearer %s", s.bearer)
        append(&cmd, "-H", auth_header)
    }
    defer if len(auth_header) > 0 do delete(auth_header)

    state, out, errout, exec_err := os.process_exec(os.Process_Desc{command = cmd[:]}, context.allocator)
    delete(out)
    delete(errout)
    _ = state
    _ = exec_err
}
