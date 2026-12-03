package mcp

import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:math/rand"
import "core:net"
import "core:os"
import "core:strings"
import "core:time"

// --- OAuth 2.1 para servidores MCP remotos ---
//
// Servidores remotos (Figma remoto, Atlassian oficial, Google) exigem OAuth.
// O fluxo implementado é o exigido pela especificação de autorização do MCP:
//
//   1. `401` na primeira chamada, com `WWW-Authenticate: Bearer resource_metadata="..."`;
//   2. leitura do Resource Metadata (RFC 9728) → lista de authorization servers;
//   3. leitura do Authorization Server Metadata (RFC 8414 / OIDC discovery);
//   4. registro dinâmico do cliente (RFC 7591), quando o servidor aceita;
//   5. Authorization Code + PKCE S256, aberto no navegador;
//   6. troca do código por access/refresh token; refresh automático quando expira.
//
// Os tokens ficam em `~/.agnt/config/oauth.json` (modo 0600), por servidor.

OAUTH_CALLBACK_PORT :: "33418"
OAUTH_CALLBACK_PATH :: "/callback"
OAUTH_TIMEOUT :: 300 // segundos esperando o usuário autorizar

// Metadados do authorization server (subconjunto que usamos).
Auth_Server_Metadata :: struct {
    issuer:                 string,
    authorization_endpoint: string,
    token_endpoint:         string,
    registration_endpoint:  string,
    // RFC 8628: só existe quando o servidor suporta device flow.
    device_authorization_endpoint: string,
    scopes_supported:       []string,
    using_explicit_default: bool, // endpoints derivados do issuer, não anunciados
}

auth_metadata_destroy :: proc(m: ^Auth_Server_Metadata) {
    if len(m.issuer) > 0 do delete(m.issuer)
    if len(m.authorization_endpoint) > 0 do delete(m.authorization_endpoint)
    if len(m.token_endpoint) > 0 do delete(m.token_endpoint)
    if len(m.registration_endpoint) > 0 do delete(m.registration_endpoint)
    if len(m.device_authorization_endpoint) > 0 do delete(m.device_authorization_endpoint)
    for scope in m.scopes_supported do delete(scope)
    delete(m.scopes_supported)
}

// Credenciais persistidas de um servidor.
OAuth_Tokens :: struct {
    access_token:  string,
    refresh_token: string,
    token_type:    string,
    scope:         string,
    expires_at:    i64, // unix segundos; 0 = sem expiração conhecida
    client_id:     string,
    client_secret: string,
    token_endpoint: string,
    resource:      string,
}

oauth_tokens_destroy :: proc(t: ^OAuth_Tokens, allocator := context.allocator) {
    for ptr in ([]^string{&t.access_token, &t.refresh_token, &t.token_type, &t.scope, &t.client_id, &t.client_secret, &t.token_endpoint, &t.resource}) {
        if len(ptr^) > 0 do delete(ptr^, allocator)
    }
    t^ = {}
}

// --- utilidades ---

// base64url sem padding (RFC 7636 exige para o code_verifier e o challenge).
base64url :: proc(data: []byte) -> string {
    encoded := base64.encode(data)
    defer delete(encoded)
    // Troca o alfabeto padrão pelo url-safe e remove o padding.
    buf := make([dynamic]byte, 0, len(encoded))
    for c in transmute([]byte)encoded {
        switch c {
        case '+': append(&buf, '-')
        case '/': append(&buf, '_')
        case '=': // descarta padding
        case:     append(&buf, c)
        }
    }
    return string(buf[:])
}

HEX_DIGITS := "0123456789ABCDEF"

// String aleatória url-safe com `n` bytes de entropia.
random_url_token :: proc(n: int) -> string {
    raw := make([]byte, n)
    defer delete(raw)
    for i in 0..<n {
        raw[i] = byte(rand.uint32() & 0xff)
    }
    return base64url(raw)
}

// `percent-encoding` de um componente de query (RFC 3986 unreserved).
percent_encode :: proc(s: string) -> string {
    buf := make([dynamic]byte, 0, len(s) + 8)
    for c in transmute([]byte)s {
        ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
              c == '-' || c == '_' || c == '.' || c == '~'
        if ok {
            append(&buf, c)
        } else {
            append(&buf, '%')
            append(&buf, HEX_DIGITS[c >> 4])
            append(&buf, HEX_DIGITS[c & 0x0f])
        }
    }
    return string(buf[:])
}

// Monta `a=1&b=2` com os valores já encodados.
//
// O buffer é um dynamic array transferido como string: quem chama libera.
// `strings.Builder` deixava o buffer intermediário no leak detector em cada
// fluxo OAuth, mesmo com o retorno liberado; o array tem dono único.
form_urlencode :: proc(pairs: [][2]string) -> string {
    buf := make([dynamic]byte)
    for pair, i in pairs {
        if i > 0 do append(&buf, '&')
        enc0 := percent_encode(pair[0])
        for c in transmute([]byte)enc0 do append(&buf, c)
        delete(enc0)
        append(&buf, '=')
        enc1 := percent_encode(pair[1])
        for c in transmute([]byte)enc1 do append(&buf, c)
        delete(enc1)
    }
    return string(buf[:])
}

// PKCE S256: base64url(SHA256(verifier)).
pkce_challenge :: proc(verifier: string) -> string {
    digest := hash.hash_string(.SHA256, verifier)
    defer delete(digest)
    return base64url(digest)
}

// Junta base e caminho sem barra dupla.
join_url :: proc(base: string, path: string) -> string {
    b := strings.trim_right(base, "/")
    if len(path) > 0 && path[0] == '/' do return strings.concatenate({b, path})
    return strings.concatenate({b, "/", path})
}

// Host de uma URL, sem esquema nem caminho.
url_host :: proc(url: string) -> string {
    rest := url
    if idx := strings.index(rest, "://"); idx >= 0 do rest = rest[idx + 3:]
    if idx := strings.index_byte(rest, '/'); idx >= 0 do rest = rest[:idx]
    return rest
}

// --- descoberta ---

// Lê `WWW-Authenticate` procurando `resource_metadata="..."`.
parse_resource_metadata_url :: proc(header: string) -> string {
    key := "resource_metadata="
    idx := strings.index(header, key)
    if idx < 0 do return ""

    rest := strings.trim_space(header[idx + len(key):])
    if len(rest) == 0 do return ""

    if rest[0] == '"' {
        end := strings.index_byte(rest[1:], '"')
        if end < 0 do return ""
        return strings.clone(rest[1:end + 1])
    }
    end := strings.index_any(rest, ", ")
    if end < 0 do return strings.clone(rest)
    return strings.clone(rest[:end])
}

// Candidatos de URL de resource metadata, na ordem da RFC 9728.
resource_metadata_candidates :: proc(server_url: string) -> []string {
    out := make([dynamic]string, context.temp_allocator)
    base := strings.trim_right(server_url, "/")

    // 1) caminho completo + /.well-known/oauth-protected-resource
    append(&out, strings.concatenate({base, "/.well-known/oauth-protected-resource"}, context.temp_allocator))
    // 2) raiz + sufixo do caminho (servidores que publicam no host)
    host := url_host(server_url)
    scheme_end := strings.index(server_url, "://")
    if scheme_end >= 0 {
        origin := server_url[:scheme_end + 3 + len(host)]
        tail := base[len(origin):]
        if len(tail) > 0 && strings.has_prefix(tail, "/") {
            append(&out, strings.concatenate({origin, "/.well-known/oauth-protected-resource", tail}, context.temp_allocator))
        }
        append(&out, strings.concatenate({origin, "/.well-known/oauth-protected-resource"}, context.temp_allocator))
    }
    return out[:]
}

// GET JSON. Devolve o `Value` parseado (dono: quem chama).
http_get_json :: proc(url: string, bearer: string = "") -> (value: json.Value, ok: bool) {
    resp, sent := http_request(Http_Request {
        method = "GET",
        url    = url,
        accept = "application/json",
        bearer = bearer,
        max_time = "20",
        follow_redirects = true,
    })
    if !sent do return nil, false
    defer http_response_destroy(&resp)

    if resp.status != 200 do return nil, false
    if len(resp.body) == 0 do return nil, false

    parsed, err := json.parse(transmute([]byte)resp.body, json.DEFAULT_SPECIFICATION, true)
    if err != nil do return nil, false
    return parsed, true
}

json_string_field :: proc(obj: json.Object, key: string, allocator := context.allocator) -> string {
    if v, has := obj[key]; has {
        if s, is_str := v.(json.String); is_str do return strings.clone(s, allocator)
    }
    return ""
}

// Authorization server a partir do Protected Resource Metadata (RFC 9728).
discover_auth_server_from_resource :: proc(resource_metadata_url: string) -> (issuer: string) {
    value, ok := http_get_json(resource_metadata_url)
    if !ok do return ""
    defer value_destroy(value)

    obj, is_obj := value.(json.Object)
    if !is_obj do return ""

    servers_value, has := obj["authorization_servers"]
    if !has do return ""
    servers, is_arr := servers_value.(json.Array)
    if !is_arr || len(servers) == 0 do return ""

    if first, is_str := servers[0].(json.String); is_str {
        return strings.clone(first)
    }
    return ""
}

// Metadados do authorization server: RFC 8414 e OIDC discovery, com fallback
// para os caminhos convencionais quando o issuer não anuncia nada.
fetch_auth_metadata :: proc(issuer: string) -> (meta: Auth_Server_Metadata, ok: bool) {
    base := strings.trim_right(issuer, "/")
    candidates := []string {
        strings.concatenate({base, "/.well-known/oauth-authorization-server"}, context.temp_allocator),
        strings.concatenate({base, "/.well-known/openid-configuration"}, context.temp_allocator),
    }

    for candidate in candidates {
        value, got := http_get_json(candidate)
        if !got do continue

        obj, is_obj := value.(json.Object)
        if !is_obj {
            value_destroy(value)
            continue
        }

        meta.issuer = json_string_field(obj, "issuer")
        meta.authorization_endpoint = json_string_field(obj, "authorization_endpoint")
        meta.token_endpoint = json_string_field(obj, "token_endpoint")
        meta.registration_endpoint = json_string_field(obj, "registration_endpoint")
        meta.device_authorization_endpoint = json_string_field(obj, "device_authorization_endpoint")

        if scopes_value, has_scopes := obj["scopes_supported"]; has_scopes {
            if scopes, is_arr := scopes_value.(json.Array); is_arr {
                out := make([dynamic]string)
                for scope in scopes {
                    if s, is_str := scope.(json.String); is_str do append(&out, strings.clone(s))
                }
                meta.scopes_supported = out[:]
            }
        }
        value_destroy(value)

        if len(meta.authorization_endpoint) > 0 && len(meta.token_endpoint) > 0 {
            // Alguns servidores não anunciam registro: nunca inventamos esse
            // endpoint, mas o resto pode ser derivado do issuer.
            if len(meta.issuer) == 0 do meta.issuer = strings.clone(base)
            return meta, true
        }
        auth_metadata_destroy(&meta)
        return {}, false
    }

    // Nenhum documento publicado: deriva os endpoints convencionais.
    meta.issuer = strings.clone(base)
    meta.authorization_endpoint = strings.concatenate({base, "/authorize"})
    meta.token_endpoint = strings.concatenate({base, "/token"})
    meta.using_explicit_default = true
    return meta, true
}

// --- registro dinâmico de cliente (RFC 7591) ---

register_client :: proc(registration_endpoint: string, redirect_uri: string, scope: string) -> (client_id: string, client_secret: string, ok: bool) {
    if len(registration_endpoint) == 0 do return "", "", false

    // Os arrays passam a pertencer a `body_obj`: quem os libera é
    // `value_destroy(body_obj)`, nunca um `defer` local (duplo free).
    redirects: json.Array
    append(&redirects, json.Value(json.String(strings.clone(redirect_uri))))

    grant_types: json.Array
    append(&grant_types, json.Value(json.String(strings.clone("authorization_code"))))
    append(&grant_types, json.Value(json.String(strings.clone("refresh_token"))))

    response_types: json.Array
    append(&response_types, json.Value(json.String(strings.clone("code"))))

    body_obj := make(json.Object)
    body_obj[strings.clone("client_name")] = json.String(strings.clone("agnt"))
    body_obj[strings.clone("redirect_uris")] = json.Value(redirects)
    body_obj[strings.clone("grant_types")] = json.Value(grant_types)
    body_obj[strings.clone("response_types")] = json.Value(response_types)
    body_obj[strings.clone("token_endpoint_auth_method")] = json.String(strings.clone("none"))
    if len(scope) > 0 {
        body_obj[strings.clone("scope")] = json.String(strings.clone(scope))
    }

    body, encoded := json.marshal(json.Value(body_obj), allocator = context.allocator)
    value_destroy(json.Value(body_obj))
    if encoded != nil do return "", "", false
    defer delete(body)

    resp, sent := http_request(Http_Request {
        method = "POST",
        url    = registration_endpoint,
        body   = string(body),
        max_time = "20",
    })
    if !sent do return "", "", false
    defer http_response_destroy(&resp)

    if resp.status != 200 && resp.status != 201 {
        fmt.printf("[OAuth] registro de cliente recusado (HTTP %d)\n", resp.status)
        return "", "", false
    }

    value, err := json.parse(transmute([]byte)resp.body, json.DEFAULT_SPECIFICATION, true)
    if err != nil do return "", "", false
    defer value_destroy(value)

    obj, is_obj := value.(json.Object)
    if !is_obj do return "", "", false

    client_id = json_string_field(obj, "client_id")
    client_secret = json_string_field(obj, "client_secret")
    if len(client_id) == 0 do return "", "", false
    return client_id, client_secret, true
}

// --- troca de código / refresh ---

token_request :: proc(token_endpoint: string, pairs: [][2]string, client_id: string, client_secret: string, resource: string, allocator := context.allocator) -> (tokens: OAuth_Tokens, ok: bool) {
    all := make([dynamic][2]string, context.temp_allocator)
    for pair in pairs do append(&all, pair)
    if len(client_id) > 0 do append(&all, [2]string{"client_id", client_id})
    if len(client_secret) > 0 do append(&all, [2]string{"client_secret", client_secret})
    if len(resource) > 0 do append(&all, [2]string{"resource", resource})

    form := form_urlencode(all[:])
    defer delete(form)

    resp, sent := http_request(Http_Request {
        method       = "POST",
        url          = token_endpoint,
        body         = form,
        content_type = "application/x-www-form-urlencoded",
        accept       = "application/json",
        max_time     = "30",
    })
    if !sent do return {}, false
    defer http_response_destroy(&resp)

    if resp.status != 200 {
        detail := strings.trim_space(resp.body)
        // `authorization_pending` é o estado NORMAL do device flow enquanto o
        // usuário não autoriza: imprimir como erro faz parecer falha a cada
        // poll. Silêncio aqui; o fluxo de device já informou o que fazer.
        if strings.contains(detail, "authorization_pending") {
            return {}, false
        }
        if len(detail) > 300 do detail = detail[:300]
        fmt.printf("[OAuth] token endpoint respondeu HTTP %d: %s\n", resp.status, detail)
        return {}, false
    }

    value, err := json.parse(transmute([]byte)resp.body, json.DEFAULT_SPECIFICATION, true)
    if err != nil do return {}, false
    defer value_destroy(value)

    obj, is_obj := value.(json.Object)
    if !is_obj do return {}, false

    tokens.access_token = json_string_field(obj, "access_token", allocator)
    tokens.refresh_token = json_string_field(obj, "refresh_token", allocator)
    tokens.token_type = json_string_field(obj, "token_type", allocator)
    tokens.scope = json_string_field(obj, "scope", allocator)

    if expires_value, has := obj["expires_in"]; has {
        #partial switch v in expires_value {
        case json.Integer:
            tokens.expires_at = time.to_unix_seconds(time.now()) + i64(v)
        case json.Float:
            tokens.expires_at = time.to_unix_seconds(time.now()) + i64(v)
        case json.String:
        }
    }

    if len(tokens.access_token) == 0 do return {}, false
    return tokens, true
}

// Porta efetiva do callback (env var permite trocar em testes).
oauth_callback_port :: proc() -> int {
    if raw, has := os.lookup_env_alloc("AGNT_OAUTH_CALLBACK_PORT", context.temp_allocator); has {
        if parsed := strconv_port(raw); parsed > 0 do return parsed
    }
    return strconv_port(OAUTH_CALLBACK_PORT)
}

// --- servidor de callback local ---

// Abre o listener do callback. Precisa vir ANTES de abrir o navegador: o
// redirect do `/authorize` chega imediatamente e, sem alguém escutando, o
// navegador recebe "connection refused" e o fluxo morre.
oauth_callback_listen :: proc() -> (socket: net.TCP_Socket, ok: bool) {
    listen_address := net.IP4_Address{127, 0, 0, 1}
    port := oauth_callback_port()

    sock, listen_err := net.listen_tcp(net.Endpoint{address = listen_address, port = port})
    if listen_err != nil {
        fmt.printf("[OAuth] não foi possível abrir a porta %d: %v\n", port, listen_err)
        return {}, false
    }
    _ = net.set_option(sock, .Receive_Timeout, 5 * time.Second)
    return sock, true
}

// Espera o redirect do navegador em `OAUTH_CALLBACK_PORT`, devolvendo `code`
// e `state`. Bloqueia até `OAUTH_TIMEOUT` segundos.
wait_for_callback :: proc(socket: net.TCP_Socket, expected_state: string) -> (code: string, ok: bool) {

    // `parse_seconds` (e não `strconv_port`): um `10m` no prazo virava 10 s,
    // porque porta e tempo não são o mesmo formato.
    timeout_seconds := oauth_timeout_seconds()
    deadline := time.time_add(time.now(), time.Duration(timeout_seconds) * time.Second)
    // `time.diff(now, deadline)` devolve o tempo restante: positivo enquanto
    // ainda vale esperar, zero/negativo quando estourou.
    for {
        if time.diff(time.now(), deadline) <= 0 do break
        client, _, accept_err := net.accept_tcp(socket)
        if accept_err != nil do continue // timeout do accept: volta ao laço
        defer net.close(client)

        request := make([]byte, 4096)
        defer delete(request)
        n, recv_err := net.recv_tcp(client, request)
        if recv_err != nil || n == 0 do continue

        line_end := strings.index_byte(string(request[:n]), '\r')
        request_line := n > 0 ? string(request[:n]) : ""
        if line_end > 0 do request_line = request_line[:line_end]

        // "GET /callback?code=...&state=... HTTP/1.1"
        path_start := strings.index_byte(request_line, ' ')
        if path_start < 0 do continue
        target := request_line[path_start + 1:]
        if space := strings.index_byte(target, ' '); space >= 0 do target = target[:space]

        if !strings.has_prefix(target, OAUTH_CALLBACK_PATH) {
            send_all(client, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
            continue
        }

        query := ""
        if q := strings.index_byte(target, '?'); q >= 0 do query = target[q + 1:]

        received_state := query_param(query, "state")
        defer delete(received_state)
        received_code := query_param(query, "code")
        received_error := query_param(query, "error")
        defer delete(received_error)
        defer delete(received_code)

        if len(expected_state) > 0 && received_state != expected_state {
            reply := "HTTP/1.1 400 Bad Request\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: 47\r\n\r\n<h1>state inválido</h1><p>Autorização recusada.</p>"
            send_all(client, reply)
            continue
        }

        if len(received_error) > 0 {
            fmt.printf("[OAuth] autorização negada: %s\n", received_error)
            reply := "HTTP/1.1 400 Bad Request\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: 41\r\n\r\n<h1>Autoriza\u00e7\u00e3o negada</h1><p>Veja o terminal.</p>"
            send_all(client, reply)
            return "", false
        }

        if len(received_code) == 0 do continue

        reply := "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: 63\r\n\r\n<h1>Autorizado</h1><p>Pode voltar ao terminal do Agnt.</p>"
        send_all(client, reply)
        return strings.clone(received_code), true
    }

    fmt.println("[OAuth] tempo esgotado esperando a autorização no navegador")
    return "", false
}

// Envia bytes até acabarem (o socket pode aceitar menos que o total).
send_all :: proc(client: net.TCP_Socket, data: string) {
    raw := transmute([]byte)data
    sent := 0
    for sent < len(raw) {
        n, err := net.send_tcp(client, raw[sent:])
        if err != nil || n <= 0 do return
        sent += n
    }
}

strconv_port :: proc(port: string) -> int {
    n := 0
    for c in transmute([]byte)port {
        if c < '0' || c > '9' do return n
        n = n * 10 + int(c - '0')
    }
    return n
}

// Valor de um parâmetro da query string (decodificado).
query_param :: proc(query: string, key: string) -> string {
    rest := query
    for {
        pair := rest
        amp := strings.index_byte(rest, '&')
        if amp >= 0 {
            pair = rest[:amp]
            rest = rest[amp + 1:]
        } else {
            rest = ""
        }

        if eq := strings.index_byte(pair, '='); eq > 0 {
            if pair[:eq] == key {
                return percent_decode(pair[eq + 1:])
            }
        }
        if len(rest) == 0 do break
    }
    return ""
}

percent_decode :: proc(s: string) -> string {
    buf := make([dynamic]byte, 0, len(s))
    i := 0
    for i < len(s) {
        if s[i] == '%' && i + 2 < len(s) {
            hi, ok1 := hex_digit(s[i + 1])
            lo, ok2 := hex_digit(s[i + 2])
            if ok1 && ok2 {
                append(&buf, hi << 4 | lo)
                i += 3
                continue
            }
        }
        if s[i] == '+' {
            append(&buf, ' ')
        } else {
            append(&buf, s[i])
        }
        i += 1
    }
    return string(buf[:])
}

hex_digit :: proc(c: byte) -> (byte, bool) {
    switch {
    case c >= '0' && c <= '9': return c - '0', true
    case c >= 'a' && c <= 'f': return c - 'a' + 10, true
    case c >= 'A' && c <= 'F': return c - 'A' + 10, true
    }
    return 0, false
}
