package tests

// Testes do cliente HTTP em processo.
//
// Cada teste sobe um servidor mínimo numa thread e faz uma requisição real
// pela rede loopback: nada é simulado, o socket é de verdade.

import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import agnt_util "../src/agnt_util"

// --- parser de URL (puro, sem rede) ---

@(test)
test_url_parse_basico :: proc(t: ^testing.T) {
    cases := []struct {
        raw:    string,
        scheme: string,
        host:   string,
        port:   int,
        path:   string,
        ok:     bool,
    }{
        {"https://api.exemplo.com/v1/chat", "https", "api.exemplo.com", 443, "/v1/chat", true},
        {"http://localhost:8080/x", "http", "localhost", 8080, "/x", true},
        {"https://host", "https", "host", 443, "/", true},
        {"http://host:99", "http", "host", 99, "/", true},
        // Query sem path.
        {"https://h?x=1", "https", "h", 443, "/?x=1", true},
        // Fragmento não vai para o servidor.
        {"https://h/a#frag", "https", "h", 443, "/a", true},
        // IPv6 literal.
        {"http://[::1]:9000/p", "http", "::1", 9000, "/p", true},
        // Recusados.
        {"ftp://h/", "", "", 0, "", false},
        {"file:///etc/passwd", "", "", 0, "", false},
        {"https://", "", "", 0, "", false},
        {"//host/path", "", "", 0, "", false},
        {"https://user:senha@h/p", "", "", 0, "", false},
        {"http://h:0/p", "", "", 0, "", false},
        {"http://h:99999/p", "", "", 0, "", false},
        {"http://h:abc/p", "", "", 0, "", false},
    }

    for c in cases {
        u, ok := agnt_util.url_parse(c.raw)
        if ok != c.ok {
            testing.expectf(t, false, "%q: esperava ok=%v", c.raw, c.ok)
            continue
        }
        if !ok do continue
        testing.expectf(t, u.scheme == c.scheme, "%q: scheme %q", c.raw, u.scheme)
        testing.expectf(t, u.host == c.host, "%q: host %q", c.raw, u.host)
        testing.expectf(t, u.port == c.port, "%q: port %d", c.raw, u.port)
        testing.expectf(t, u.path == c.path, "%q: path %q", c.raw, u.path)
    }
}

@(test)
test_url_resolve_relativo :: proc(t: ^testing.T) {
    base, _ := agnt_util.url_parse("https://a.com/dir/arq")

    r1, _ := agnt_util.url_resolve(base, "https://b.com/x")
    testing.expect_value(t, r1, "https://b.com/x")

    r2, _ := agnt_util.url_resolve(base, "/raiz")
    testing.expect_value(t, r2, "https://a.com/raiz")

    r3, _ := agnt_util.url_resolve(base, "filho")
    testing.expect_value(t, r3, "https://a.com/dir/filho")

    // Porta não padrão tem que sobreviver ao redirect relativo.
    base2, _ := agnt_util.url_parse("http://a.com:8080/dir/arq")
    r4, _ := agnt_util.url_resolve(base2, "/z")
    testing.expect_value(t, r4, "http://a.com:8080/z")
}

// --- servidor de teste ---

// Uma resposta roteirizada por caminho. O servidor lê a requisição até o fim
// (headers + Content-Length) e responde o que o roteiro mandar.
Mock_Route :: struct {
    path:   string,
    // Resposta crua, enviada byte a byte. Permite testar chunked, sem
    // Content-Length, status de erro etc.
    response: string,
    // Fecha a conexão no meio do corpo, para testar truncamento.
    truncate_at: int,
}

Mock_Server :: struct {
    listener: net.TCP_Socket,
    routes:   []Mock_Route,
    port:     int,
    // Preenchido pelo servidor: o que ele recebeu na última requisição.
    last_request: string,
    // Quantas requisições recebeu.
    hits:     int,
    mu:       ^sync.Mutex,
    // Flag POR servidor: com uma global, um mock sinalizava o outro e o `join`
    // de um deles esperava para sempre.
    done:     bool,
}

// Sobe o servidor em thread e devolve a porta. O chamador deve chamar
// `mock_stop` no fim.
mock_start :: proc(t: ^testing.T, routes: []Mock_Route, hits: ^int, last_req: ^string, mu: ^sync.Mutex) -> (port: int, state: ^Mock_Server, th: ^thread.Thread) {
    ep, parsed := net.parse_endpoint("127.0.0.1:0")
    if !parsed {
        testing.expect(t, false, "endpoint inválido")
        return 0, nil, nil
    }
    listener, listen_err := net.listen_tcp(ep)
    if listen_err != nil {
        testing.expectf(t, false, "listen falhou: %v", listen_err)
        return 0, nil, nil
    }
    bound, _ := net.bound_endpoint(listener)

    s := new(Mock_Server)
    s.listener = listener
    s.routes = routes
    s.port = bound.port
    s.hits = 0
    s.mu = mu
    if hits != nil do s.hits = hits^


    th = thread.create_and_start_with_poly_data(s, mock_loop)
    return bound.port, s, th
}

mock_loop :: proc(s: ^Mock_Server) {
    for {
        if s.done do break
        sock, _, err := net.accept_tcp(s.listener)
        if err != nil do break
        mock_handle(s, sock)
        net.close(sock)
    }
}

mock_handle :: proc(s: ^Mock_Server, sock: net.TCP_Socket) {
    // Lê headers.
    raw := strings.builder_make()
    defer strings.builder_destroy(&raw)
    buf: [4096]byte

    header_end := -1
    for header_end < 0 {
        n, recv_err := net.recv(sock, buf[:])
        if n <= 0 || recv_err != nil do return
        strings.write_bytes(&raw, buf[:n])
        if idx := strings.index(string(raw.buf[:strings.builder_len(raw)]), "\r\n\r\n"); idx >= 0 {
            header_end = idx
        }
        if strings.builder_len(raw) > 64 * 1024 do return
    }

    request_head := string(raw.buf[:header_end])
    // Content-Length?
    body_len := 0
    if cl_pos := strings.index(request_head, "Content-Length: "); cl_pos >= 0 {
        digits := request_head[cl_pos + len("Content-Length: "):]
        if nl := strings.index(digits, "\r\n"); nl >= 0 do digits = digits[:nl]
        for ch in digits {
            if ch < '0' || ch > '9' do break
            body_len = body_len * 10 + int(ch - '0')
        }
    }
    already := strings.builder_len(raw) - (header_end + 4)
    remaining := body_len - already
    for remaining > 0 {
        n, recv_err := net.recv(sock, buf[:min(len(buf), remaining)])
        // `n <= 0` sem erro = conexão fechada. Sem esta checagem, um
        // Content-Length maior que o corpo (0 é o caso comum) fazia o mock
        // girar para sempre e a suíte inteira travar.
        if n <= 0 || recv_err != nil do break
        strings.write_bytes(&raw, buf[:n])
        remaining -= n
    }

    if s.mu != nil {
        sync.mutex_lock(s.mu)
        s.hits += 1
        s.last_request = strings.clone(string(raw.buf[:strings.builder_len(raw)]))
        sync.mutex_unlock(s.mu)
    }

    // Rota: primeiro caminho da requisição.
    path := request_head
    if sp := strings.index(path, " "); sp >= 0 {
        path = path[sp + 1:]
        if sp2 := strings.index(path, " "); sp2 >= 0 do path = path[:sp2]
    }

    for route in s.routes {
        if route.path == path {
            resp := route.response
            if route.truncate_at > 0 && route.truncate_at < len(resp) {
                _, _ = net.send(sock, transmute([]byte)resp[:route.truncate_at])
                return
            }
            sent := 0
            for sent < len(resp) {
                n, _ := net.send(sock, transmute([]byte)resp[sent:])
                if n <= 0 do return
                sent += n
            }
            return
        }
    }

    not_found := "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nnao-encon"
    _, _ = net.send(sock, transmute([]byte)not_found)
}

mock_stop :: proc(th: ^thread.Thread, s: ^Mock_Server) {
    if s != nil {
        s.done = true
        // Fechar o listener NÃO acorda um `accept` bloqueado em outra thread no
        // Linux: a thread ficaria parada para sempre e a suíte inteira travaria
        // no `join`. Uma conexão de "acorda" resolve: o accept retorna, o laço
        // vê `done` e sai.
        wake, wake_err := net.dial_tcp_from_hostname_and_port_string(
            fmt.tprintf("127.0.0.1:%d", s.port))
        if wake_err == nil do net.close(wake)
        net.close(s.listener)
    }
    if th != nil {
        thread.join(th)
        thread.destroy(th)
    }
    // `mock_start` faz `new(Mock_Server)`; sem isto cada teste vazava 72 B.
    if s != nil do free(s)
}

// --- requisições de verdade ---

@(test)
test_http_get_simples :: proc(t: ^testing.T) {
    routes := []Mock_Route{
        {"/ok", "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nolaaa", 0},
    }
    hits := 0
    last := ""
    mu: sync.Mutex
    port, s, th := mock_start(t, routes, &hits, &last, &mu)
    if s == nil do return
    defer mock_stop(th, s)

    port_str := agnt_util.int_to_string(port)
    defer delete(port_str)
    url := strings.concatenate({"http://127.0.0.1:", port_str, "/ok"})
    defer delete(url)

    resp, err := agnt_util.http_do({method = "GET", url = url})
    defer agnt_util.http_response_destroy(&resp)

    testing.expect_value(t, err, agnt_util.Http_Error.None)
    testing.expect_value(t, resp.status, 200)
    testing.expect_value(t, string(resp.body), "olaaa")

    // O servidor tem que ter recebido um Host correto.
    testing.expect(t, strings.contains(s.last_request, "Host: 127.0.0.1:"), "Host ausente ou errado")
    testing.expect(t, strings.contains(s.last_request, "Connection: close"), "Connection: close ausente")
}

@(test)
test_http_post_com_corpo :: proc(t: ^testing.T) {
    routes := []Mock_Route{
        {"/v1", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}", 0},
    }
    hits := 0
    last := ""
    mu: sync.Mutex
    port, s, th := mock_start(t, routes, &hits, &last, &mu)
    if s == nil do return
    defer mock_stop(th, s)

    port_str := agnt_util.int_to_string(port)
    defer delete(port_str)
    url := strings.concatenate({"http://127.0.0.1:", port_str, "/v1"})
    defer delete(url)

    payload := `{"model":"x","messages":[{"role":"user","content":"oi"}]}`
    headers := []agnt_util.Header{
        {"Authorization", "Bearer segredo-de-teste"},
    }
    resp, err := agnt_util.http_do({
        method = "POST",
        url = url,
        headers = headers,
        body = payload,
    })
    defer agnt_util.http_response_destroy(&resp)

    testing.expect_value(t, err, agnt_util.Http_Error.None)
    testing.expect_value(t, resp.status, 200)

    // O que o servidor recebeu tem que ser exatamente o payload, com o header.
    testing.expect(t, strings.contains(s.last_request, "Authorization: Bearer segredo-de-teste"), "header não chegou")
    testing.expect(t, strings.contains(s.last_request, payload), "corpo não chegou íntegro")
}

@(test)
test_http_chunked :: proc(t: ^testing.T) {
    // Corpo em três chunks, incluindo um vazio terminador.
    routes := []Mock_Route{
        {"/chunk", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" +
                   "5\r\nhello\r\n" +
                   "6\r\n mundo\r\n" +
                   "0\r\n\r\n", 0},
    }
    hits := 0
    last := ""
    mu: sync.Mutex
    port, s, th := mock_start(t, routes, &hits, &last, &mu)
    if s == nil do return
    defer mock_stop(th, s)

    port_str := agnt_util.int_to_string(port)
    defer delete(port_str)
    url := strings.concatenate({"http://127.0.0.1:", port_str, "/chunk"})
    defer delete(url)

    resp, err := agnt_util.http_do({method = "GET", url = url})
    defer agnt_util.http_response_destroy(&resp)

    testing.expect_value(t, err, agnt_util.Http_Error.None)
    testing.expect_value(t, string(resp.body), "hello mundo")
}

@(test)
test_http_sem_content_length :: proc(t: ^testing.T) {
    // Sem Content-Length nem chunked: lê até fechar.
    routes := []Mock_Route{
        {"/stream", "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nate-o-fim", 0},
    }
    hits := 0
    last := ""
    mu: sync.Mutex
    port, s, th := mock_start(t, routes, &hits, &last, &mu)
    if s == nil do return
    defer mock_stop(th, s)

    port_str := agnt_util.int_to_string(port)
    defer delete(port_str)
    url := strings.concatenate({"http://127.0.0.1:", port_str, "/stream"})
    defer delete(url)

    resp, err := agnt_util.http_do({method = "GET", url = url})
    defer agnt_util.http_response_destroy(&resp)

    testing.expect_value(t, err, agnt_util.Http_Error.None)
    testing.expect_value(t, string(resp.body), "ate-o-fim")
}

@(test)
test_http_redirect :: proc(t: ^testing.T) {
    routes := []Mock_Route{
        {"/de", "HTTP/1.1 302 Found\r\nLocation: /para\r\nContent-Length: 0\r\n\r\n", 0},
        {"/para", "HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\nchegou!", 0},
    }
    hits := 0
    last := ""
    mu: sync.Mutex
    port, s, th := mock_start(t, routes, &hits, &last, &mu)
    if s == nil do return
    defer mock_stop(th, s)

    port_str := agnt_util.int_to_string(port)
    defer delete(port_str)
    url := strings.concatenate({"http://127.0.0.1:", port_str, "/de"})
    defer delete(url)

    resp, err := agnt_util.http_do({method = "GET", url = url})
    defer agnt_util.http_response_destroy(&resp)

    testing.expect_value(t, err, agnt_util.Http_Error.None)
    testing.expect_value(t, resp.status, 200)
    testing.expect_value(t, string(resp.body), "chegou!")
}

@(test)
test_http_erro_do_servidor_nao_e_erro_de_rede :: proc(t: ^testing.T) {
    // 401 chega como resposta, não como falha: quem decide o que fazer é quem
    // chamou (é assim que o provider distingue chave errada de rede caída).
    routes := []Mock_Route{
        {"/err", "HTTP/1.1 401 Unauthorized\r\nContent-Length: 14\r\n\r\nchave-invalida", 0},
    }
    hits := 0
    last := ""
    mu: sync.Mutex
    port, s, th := mock_start(t, routes, &hits, &last, &mu)
    if s == nil do return
    defer mock_stop(th, s)

    port_str := agnt_util.int_to_string(port)
    defer delete(port_str)
    url := strings.concatenate({"http://127.0.0.1:", port_str, "/err"})
    defer delete(url)

    resp, err := agnt_util.http_do({method = "GET", url = url})
    defer agnt_util.http_response_destroy(&resp)

    testing.expect_value(t, err, agnt_util.Http_Error.None)
    testing.expect_value(t, resp.status, 401)
    testing.expect_value(t, string(resp.body), "chave-invalida")
}

@(test)
test_http_conexao_recusada :: proc(t: ^testing.T) {
    // Porta reservada e liberada: ninguém escutando.
    ep, _ := net.parse_endpoint("127.0.0.1:0")
    sock, _ := net.listen_tcp(ep)
    bound, _ := net.bound_endpoint(sock)
    net.close(sock)

    port_str := agnt_util.int_to_string(bound.port)
    defer delete(port_str)
    url := strings.concatenate({"http://127.0.0.1:", port_str, "/x"})
    defer delete(url)

    _, err := agnt_util.http_do({method = "GET", url = url, timeout = 2 * time.Second})
    testing.expect(t, err != agnt_util.Http_Error.None, "conexão recusada devia ser erro")
}

@(test)
test_http_url_invalida :: proc(t: ^testing.T) {
    _, err := agnt_util.http_do({method = "GET", url = "ftp://exemplo/x"})
    testing.expect_value(t, err, agnt_util.Http_Error.Bad_Url)

    _, err2 := agnt_util.http_do({method = "GET", url = "nao-e-url"})
    testing.expect_value(t, err2, agnt_util.Http_Error.Bad_Url)
}

@(test)
test_http_streaming_nao_acumula :: proc(t: ^testing.T) {
    // O callback recebe os pedaços e pode abortar.
    routes := []Mock_Route{
        {"/s", "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123456789", 0},
    }
    hits := 0
    last := ""
    mu: sync.Mutex
    port, s, th := mock_start(t, routes, &hits, &last, &mu)
    if s == nil do return
    defer mock_stop(th, s)

    port_str := agnt_util.int_to_string(port)
    defer delete(port_str)
    url := strings.concatenate({"http://127.0.0.1:", port_str, "/s"})
    defer delete(url)

    State :: struct {
        total: int,
        stop_after: int,
    }
    state := State{0, 5}
    cb :: proc(user: rawptr, chunk: []byte) -> bool {
        st := cast(^State)user
        st.total += len(chunk)
        return st.total < st.stop_after
    }
    resp, err := agnt_util.http_do_stream({method = "GET", url = url}, {}, &state, cb)
    testing.expect_value(t, err, agnt_util.Http_Error.None)
    testing.expect_value(t, resp.status, 200)
    // O callback parou de acumular depois do limite; o cliente não deve forçar
    // a leitura do resto.
    testing.expect(t, state.total >= 5, "callback não recebeu nada")
}

// --- verificação de NOME no certificado (regressão de segurança) ---
//
// O defeito: `SSL_VERIFY_PEER` só confere a ASSINATURA e a validade. Sem
// `X509_VERIFY_PARAM_set1_host`, qualquer certificado emitido por uma CA
// confiável vale para qualquer domínio — um proxy com CA corporativa
// intercepta tudo e o cliente não reclama. Foi provado fora da suíte: com um
// certificado emitido para `wrong.example` servido em `localhost`, o
// `verify_result` voltava 0 e o corpo era lido.
//
// Este teste cobre a PRÉ-CONDIÇÃO, não o efeito: confirma que a biblioteca
// resolveu os dois símbolos sem os quais a verificação de nome não existe.
// Sem eles `tls_load()` falha e `https` fica indisponível — falha fechada.
// O efeito (recusar certificado de outro domínio) está medido em
// docs/tls-nome-do-certificado.md.
@(test)
test_tls_carrega_simbolos_de_verificacao_de_nome :: proc(t: ^testing.T) {
    if !agnt_util.tls_available() do return

    testing.expect(t, agnt_util.tls_name_check_ready(),
        "SSL_get0_param/set1_host ausentes: nenhum certificado seria recusado por nome")
}
