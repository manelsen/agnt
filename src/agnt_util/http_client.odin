package agnt_util

// Cliente HTTP/1.1 mínimo, em processo.
//
// Existe para tirar o `curl` do caminho das credenciais. A troca de subprocesso
// por código próprio resolve de uma vez:
//
//   - o token deixa de existir em qualquer lugar fora da memória do processo
//     (sem arquivo `--config`, sem argv, sem `/proc/<pid>/cmdline`);
//   - o payload deixa de precisar de arquivo temporário;
//   - erros de rede viram valores, não `exit_code` do curl.
//
// O que ele faz: HTTP/1.1 com `Connection: close` (sem keep-alive, sem pool),
// GET/POST/DELETE, headers arbitrários, `Content-Length` ou `chunked` na
// resposta, redirects 301/302/303/307/308, TLS por `tls.odin`.
// O que ele não faz, de propósito: cookies, proxy, compressão, autenticação
// (além de header pronto), HTTP/2, IPv6-first, retry — cada um é código de
// verdade e nenhum é necessário hoje.

import "core:c"
import "core:net"
import "core:strings"
import "core:time"

// Teto de corpo aceito. Uma resposta maior é truncada com erro explícito: um
// servidor malformado não pode consumir memória sem limite.
Http_Max_Body :: 32 * 1024 * 1024

// Teto para headers de resposta (servidor que manda header infinito).
Http_Max_Header :: 256 * 1024

// Teto de redirects seguidos.
Http_Max_Redirects :: 5

Http_Error :: enum {
	None,
	Bad_Url,
	Unsupported_Scheme, // ex.: ftp://
	Tls_Unavailable,    // libssl ausente e a URL é https
	Dns,                // não resolveu o host
	Connect,            // recusado, sem rota, timeout de conexão
	Tls_Handshake,      // certificado, protocolo, hostname
	Timeout,            // conectou mas não respondeu a tempo
	Protocol,           // resposta não é HTTP/1.x, ou malformada
	Too_Large,          // corpo acima de Http_Max_Body
	Too_Many_Redirects,
	Closed,             // conexão fechada no meio
}

Http_Request :: struct {
	method:  string, // "GET", "POST", "DELETE"
	url:     string,
	headers: []Header, // além dos que o cliente gera
	body:    string,   // vazio = sem corpo
	timeout: time.Duration, // 0 = 120s
}

Header :: struct {
	name:  string,
	value: string,
}

Http_Response :: struct {
	status:  int,
	headers: []Header, // todos os headers da resposta final, com strings clonadas
	body:    []byte,
	// URL final, depois de redirects — útil para resolver `Location` relativo.
	final_url: string,
}

// Libera corpo, headers e as strings dos headers. Quem recebe uma
// `Http_Response` deve chamar isto (ou dar free equivalente) — `delete` no
// corpo sozinho deixaria os nomes e valores dos headers vazando.
http_response_destroy :: proc(resp: ^Http_Response) {
	delete(resp.body)
	for h in resp.headers {
		delete(h.name)
		delete(h.value)
	}
	delete(resp.headers)
	resp^ = {}
}

// Chama `on_chunk` a cada pedaço de corpo, na ordem. Devolve `false` para
// abortar a leitura (o chamador já decidiu que não quer mais).
Http_Chunk_Cb :: #type proc(user: rawptr, chunk: []byte) -> bool

Http_Options :: struct {
	// Segue redirects automaticamente. Desligado para POST com corpo, a menos
	// que o chamador queira (301/302 transformam POST em GET por convenção).
	no_redirect: bool,
}

// Executa a requisição de uma vez, devolvendo o corpo inteiro.
http_do :: proc(
	req: Http_Request,
	opts := Http_Options{},
	allocator := context.allocator,
) -> (resp: Http_Response, err: Http_Error) {
	builder := strings.builder_make(allocator)
	// O buffer do builder passa a pertencer a `resp.body` quando a requisição dá
	// certo. Destruir o builder sem essa marca liberaria a memória que o chamador
	// recebeu — e o `delete` dele estouraria o heap (foi um segfault real).
	transferred := false
	defer {
		if !transferred do strings.builder_destroy(&builder)
	}

	state := Collect_State {
		builder = &builder,
		limit   = Http_Max_Body,
	}
	resp, err = http_do_stream(req, opts, &state, http_collect_chunk, allocator)
	if state.over {
		return {}, .Too_Large
	}
	if err == .None {
		resp.body = transmute([]byte)strings.to_string(builder)
		transferred = true
	}
	return
}

// Estado do coletor de corpo: prefixo do builder com um teto de tamanho.
Collect_State :: struct {
	builder: ^strings.Builder,
	limit:   int,
	over:    bool,
}

@(private="file")
http_collect_chunk :: proc(user: rawptr, chunk: []byte) -> bool {
	state := cast(^Collect_State)user
	if strings.builder_len(state.builder^) + len(chunk) > state.limit {
		state.over = true
		return false
	}
	strings.write_bytes(state.builder, chunk)
	return true
}

// Núcleo: abre conexão, escreve a requisição, lê a resposta em pedaços.
http_do_stream :: proc(
	req_in: Http_Request,
	opts: Http_Options,
	user: rawptr,
	on_chunk: Http_Chunk_Cb,
	allocator := context.allocator,
) -> (resp: Http_Response, err: Http_Error) {
	req := req_in
	url := req.url
	redirects := 0

	for {
		u, ok := url_parse(url)
		if !ok {
			return {}, .Bad_Url
		}

		conn: Conn
		switch u.scheme {
		case "https":
			if !tls_available() {
				return {}, .Tls_Unavailable
			}
		case "http":
		// nada a fazer
		case:
			return {}, .Unsupported_Scheme
		}

		conn, err = conn_open(u, req.timeout)
		if err != .None do return {}, err

		// Um redirect vira outra requisição: o corpo original só pode ser
		// reenviado quando o método não muda.
		headers_out: [dynamic]Header
		status, location, location_owned, rerr := conn_exchange(&conn, u, req, !opts.no_redirect, user, on_chunk, &headers_out)
		conn_close(&conn)

		switch {
		case rerr == .Too_Large:
			return {}, .Too_Large
		case rerr != .None:
			return {}, rerr
		}

		if status >= 300 && status < 400 && len(location) > 0 && !opts.no_redirect {
			redirects += 1
			if redirects > Http_Max_Redirects {
				delete(location_owned)
				return {}, .Too_Many_Redirects
			}
			next, resolve_ok := url_resolve(u, location)
			delete(location_owned)
			if !resolve_ok {
				return {}, .Protocol
			}
			// 303 (e 301/302 por convenção) transformam POST em GET.
			if status == 303 || ((status == 301 || status == 302) && req.method != "GET") {
				req.method = "GET"
				req.body = ""
			}
			url = next
			continue
		}

		delete(location_owned)
		resp.status = status
		resp.final_url = url
		resp.headers = headers_out[:]
		return resp, .None
	}
}

// Conexão aberta — TCP puro ou TCP + TLS.
Conn :: struct {
	sock:  net.TCP_Socket,
	tls:   SSL,
	ctx:   SSL_CTX,
	using_: bool,
	secure: bool,
}

@(private="file")
conn_open :: proc(u: Url, timeout_in: time.Duration) -> (c: Conn, err: Http_Error) {
	timeout := timeout_in
	if timeout <= 0 do timeout = 120 * time.Second

	// Resolve o host e tenta os endereços em ordem. Não há timeout próprio de
	// conexão: o pior caso é o do resolvedor do sistema.
	port_str := port_to_string(u.port)
	defer delete(port_str)
	target := strings.concatenate({u.host, ":", port_str})
	defer delete(target)
	sock, dial_err := net.dial_tcp_from_hostname_and_port_string(target)
	if dial_err != nil {
		return {}, .Dns
	}

	_ = net.set_option(sock, .Receive_Timeout, timeout)
	_ = net.set_option(sock, .Send_Timeout, timeout)
	// Sem isto, um write num socket já fechado derruba o processo com SIGPIPE.
	_ = net.set_option(sock, .No_SIGPIPE_From_EPIPE, true)

	c.sock = sock

	if u.scheme == "https" {
		if !tls_load() {
			net.close(sock)
			return {}, .Tls_Unavailable
		}
		// Um cstring só, compartilhado entre SNI e verificação de nome.
		host_c := strings.clone_to_cstring(u.host, context.temp_allocator)
		lib := &ssl_state.lib
		meth := lib.TLS_client_method()
		ctx := lib.SSL_CTX_new(meth)
		if ctx == nil {
			net.close(sock)
			return {}, .Tls_Handshake
		}
		// Verificação de certificado ligada. `set_default_verify_paths` usa o
		// bundle do sistema (/etc/ssl/certs); sem ele, todo handshake falharia.
		lib.SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, nil)
		lib.SSL_CTX_set_default_verify_paths(ctx)

		ssl := lib.SSL_new(ctx)
		if ssl == nil {
			lib.SSL_CTX_free(ctx)
			net.close(sock)
			return {}, .Tls_Handshake
		}
		// --- verificação do NOME no certificado ---
		//
		// `SSL_VERIFY_PEER` confirma só que o certificado foi assinado por uma
		// CA confiável e não está expirado. NÃO confirma que ele é do host
		// pedido: qualquer CA do sistema vale para qualquer domínio. Sem esta
		// checagem, um proxy com CA corporativa instala um certificado emitido
		// para `outro.dominio` e a conexão passa — comprovado antes da
		// correção (`verify_result=0` com certificado de outro nome).
		//
		// É obrigatória, não opcional: sem os símbolos, o handshake falha em vez
		// de degradar para "confia em qualquer certificado".
		param := lib.SSL_get0_param(ssl)
		// NÃO ligar `NO_PARTIAL_WILDCARDS` aqui: medido contra o OpenSSL,
		// ele recusa `api.exemplo.com` para um certificado `*.exemplo.com`
		// (que é válido e é o que CDNs usam) e ainda recusa `a.a.exemplo.com`.
		// Sem a flag, o comportamento padrão já é o seguro: `a.a.exemplo.com`
		// para certificado `*.a.exemplo.com` é rejeitado — ele só permitiria
		// o caso "curinga parcial", que nenhuma CA emite.
		//
		// Qualquer falha daqui em diante libera ssl, ctx e socket.
		if param == nil || lib.X509_VERIFY_PARAM_set1_host(param, host_c, 0) != 1 {
			lib.SSL_free(ssl)
			lib.SSL_CTX_free(ctx)
			net.close(sock)
			return {}, .Tls_Handshake
		}

		// SNI: sem isto, servidores com vários hosts no mesmo IP (a maioria dos
		// CDNs) devolvem o certificado errado. Reusa o mesmo cstring.
		lib.SSL_ctrl(ssl, SSL_CTRL_SET_TLSEXT_HOSTNAME, TLSEXT_NAMETYPE_host_name, rawptr(host_c))

		fd := c_int(int(sock))
		if lib.SSL_set_fd(ssl, fd) != 1 {
			lib.SSL_free(ssl)
			lib.SSL_CTX_free(ctx)
			net.close(sock)
			return {}, .Tls_Handshake
		}
		if lib.SSL_connect(ssl) != 1 {
			lib.SSL_free(ssl)
			lib.SSL_CTX_free(ctx)
			net.close(sock)
			return {}, .Tls_Handshake
		}
		if lib.SSL_get_verify_result(ssl) != 0 {
			lib.SSL_free(ssl)
			lib.SSL_CTX_free(ctx)
			net.close(sock)
			return {}, .Tls_Handshake
		}

		c.tls = ssl
		c.ctx = ctx
		c.secure = true
	}

	c.using_ = true
	return c, .None
}

@(private="file")
conn_close :: proc(c: ^Conn) {
	if !c.using_ do return
	if c.secure && c.tls != nil {
		ssl_state.lib.SSL_free(c.tls)
	}
	if c.ctx != nil {
		ssl_state.lib.SSL_CTX_free(c.ctx)
	}
	net.close(c.sock)
	c.using_ = false
}

@(private="file")
conn_write :: proc(c: ^Conn, data: []byte) -> Http_Error {
	offset := 0
	for offset < len(data) {
		n: int
		if c.secure {
			written := ssl_state.lib.SSL_write(c.tls, rawptr(&data[offset]), c_int(len(data) - offset))
			if written <= 0 do return .Closed
			n = int(written)
		} else {
			sent, send_err := net.send(c.sock, data[offset:])
			if send_err != nil || sent <= 0 do return .Closed
			n = sent
		}
		offset += n
	}
	return .None
}

@(private="file")
conn_read :: proc(c: ^Conn, buf: []byte) -> (n: int, err: Http_Error) {
	if c.secure {
		got := ssl_state.lib.SSL_read(c.tls, rawptr(raw_data(buf)), c_int(len(buf)))
		if got > 0 do return int(got), .None
		switch ssl_state.lib.SSL_get_error(c.tls, got) {
		case SSL_ERROR_ZERO_RETURN:
			return 0, .None
		case SSL_ERROR_WANT_READ, SSL_ERROR_WANT_WRITE:
			return 0, .Timeout
		}
		return 0, .Closed
	}
	got, recv_err := net.recv(c.sock, buf)
	if recv_err != nil {
		// Timeout de leitura chega aqui como erro genérico.
		return 0, .Timeout
	}
	return got, .None
}

// Escreve a requisição e lê a resposta. Devolve status e `Location` (clonado,
// quando há redirect).
@(private="file")
conn_exchange :: proc(
	c: ^Conn,
	u: Url,
	req: Http_Request,
	want_location: bool,
	user: rawptr,
	on_chunk: Http_Chunk_Cb,
	out_headers: ^[dynamic]Header,
) -> (status: int, location: string, location_owned: string, err: Http_Error) {
	// --- montagem da requisição ---
	// Alocador próprio, liberado no fim: usar `context.temp_allocator` aqui e
	// limpá-lo com `free_all` invalidaria strings que o CHAMADOR guardou nessa
	// arena (o fluxo OAuth monta o `redirect_uri` com `tprintf` e continua
	// usando depois desta chamada — virou 31 bytes NUL quando eu limpava).
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)

	host_header := url_host_header(u, context.allocator)
	defer delete(host_header)
	strings.write_string(&sb, req.method)
	strings.write_string(&sb, " ")
	strings.write_string(&sb, u.path)
	strings.write_string(&sb, " HTTP/1.1\r\nHost: ")
	strings.write_string(&sb, host_header)
	strings.write_string(&sb, "\r\n")

	has_accept := false
	has_content_type := false
	has_ua := false
	for h in req.headers {
		if strings.equal_fold(h.name, "accept") do has_accept = true
		if strings.equal_fold(h.name, "content-type") do has_content_type = true
		if strings.equal_fold(h.name, "user-agent") do has_ua = true
	}

	if !has_ua {
		strings.write_string(&sb, "User-Agent: agnt/1.0\r\n")
	}
	if !has_accept {
		strings.write_string(&sb, "Accept: */*\r\n")
	}
	if len(req.body) > 0 && !has_content_type {
		strings.write_string(&sb, "Content-Type: application/json\r\n")
	}
	for h in req.headers {
		strings.write_string(&sb, h.name)
		strings.write_string(&sb, ": ")
		strings.write_string(&sb, h.value)
		strings.write_string(&sb, "\r\n")
	}
	if len(req.body) > 0 {
		strings.write_string(&sb, "Content-Length: ")
		length_str := int_to_string(len(req.body), context.allocator)
		defer delete(length_str)
		strings.write_string(&sb, length_str)
		strings.write_string(&sb, "\r\n")
	}
	// Sem keep-alive: a resposta termina quando o servidor fecha, o que
	// dispensa Content-Length quando ele não vem.
	strings.write_string(&sb, "Connection: close\r\n\r\n")
	strings.write_string(&sb, req.body)

	// O buffer já está montado; o token só existe aqui e no socket.
	if werr := conn_write(c, transmute([]byte)strings.to_string(sb)); werr != .None {
		return 0, "", "", werr
	}

	// --- leitura ---
	reader: Response_Reader
	reader_init(&reader, c, user, on_chunk)

	line, line_err := reader_read_until(&reader, '\n')
	if line_err != .None {
		delete(line)
		return 0, "", "", line_err
	}
	defer delete(line)
	status_line := strings.trim_right_space(string(line))
	// "HTTP/1.1 200 OK" → 200.
	//
	// HTTP/1.0 é aceito: `http.server` do Python responde 1.0 por padrão, e um
	// cliente que só fala 1.1 tratava servidor válido como protocolo inválido.
	if !strings.has_prefix(status_line, "HTTP/1.") && !strings.has_prefix(status_line, "HTTP/1") {
		return 0, "", "", .Protocol
	}
	sp := strings.index_byte(status_line, ' ')
	if sp < 0 || len(status_line) < sp + 4 {
		return 0, "", "", .Protocol
	}
	code_str := status_line[sp + 1:]
	if sp2 := strings.index_byte(code_str, ' '); sp2 > 0 {
		code_str = code_str[:sp2]
	}
	status_num := 0
	for ch in code_str {
		if ch < '0' || ch > '9' do return 0, "", "", .Protocol
		status_num = status_num * 10 + int(ch - '0')
	}
	if status_num < 100 || status_num > 599 {
		return 0, "", "", .Protocol
	}

	// --- headers de resposta ---
	content_length := -1
	chunked := false
	connection_close := false
	seen_bytes := 0
	for {
			hline, herr := reader_read_until(&reader, '\n')
			if herr != .None {
			delete(hline)
			return 0, "", "", herr
		}
		defer delete(hline)
		seen_bytes += len(hline)
		if seen_bytes > Http_Max_Header do return 0, "", "", .Protocol

		text := strings.trim_right_space(string(hline))
		if len(text) == 0 do break // fim dos headers

		colon := strings.index_byte(text, ':')
		if colon <= 0 do continue // header malformado: ignorar em vez de falhar
		name := text[:colon]
		value := strings.trim_space(text[colon + 1:])

		switch {
		case strings.equal_fold(name, "content-length"):
			length := 0
			valid := len(value) > 0
			for ch in value {
				if ch < '0' || ch > '9' {
					valid = false
					break
				}
				length = length * 10 + int(ch - '0')
				if length > Http_Max_Body {
					return 0, "", "", .Too_Large
				}
			}
			if valid do content_length = length
		case strings.equal_fold(name, "connection"):
			lowered := strings.to_lower(value, context.allocator)
			defer delete(lowered)
			if strings.contains(lowered, "close") do connection_close = true
		case strings.equal_fold(name, "transfer-encoding"):
			lowered := strings.to_lower(value, context.allocator)
			defer delete(lowered)
			if strings.contains(lowered, "chunked") {
				chunked = true
			}
		case strings.equal_fold(name, "location"):
			// Todos os headers vão para a resposta; o chamador escolhe o que usar
			// (o MCP depende de Mcp-Session-Id e WWW-Authenticate).
			if want_location && status_num >= 300 && status_num < 400 {
				location = strings.clone(value)
				location_owned = location
			}
		}

		append(out_headers, Header {
			name  = strings.clone(name),
			value = strings.clone(value),
		})
	}

	// --- corpo ---
	// Sem corpo por definição. Não levar em conta Content-Length aqui: um
	// `Keep-Alive: timeout=...` junto de `Connection: close` deixa o servidor
	// segurando a conexão até o timeout dele, e ler os bytes "prometidos" trava.
	if status_num == 204 || status_num == 304 || req.method == "HEAD" {
		return status_num, location, location_owned, .None
	}

	if chunked {
		if cerr := read_chunked(&reader); cerr != .None {
			return status_num, location, location_owned, cerr
		}
		return status_num, location, location_owned, .None
	}

	if content_length < 0 || connection_close {
		// Servidor vai fechar a conexão: ler até o fim é a delimitação mais
		// segura. Com `Connection: close`, o `Content-Length` pode estar errado
		// (ou maior que o corpo real) sem que o cliente tenha como saber antes.
		buf: [16 * 1024]byte
		for {
				n, rerr := reader_read(&reader, buf[:])
			if n > 0 {
				if !on_chunk(user, buf[:n]) {
					return status_num, location, location_owned, .None
				}
			}
			if rerr == .Closed do break
			if rerr != .None {
				return status_num, location, location_owned, rerr
			}
			if n == 0 do break
		}
		return status_num, location, location_owned, .None
	}

	if content_length >= 0 {
		remaining := content_length
		buf: [16 * 1024]byte
		for remaining > 0 {
			want := min(len(buf), remaining)
			n, rerr := reader_read(&reader, buf[:want])
			if n > 0 {
				if !on_chunk(user, buf[:n]) {
					return status_num, location, location_owned, .None
				}
				remaining -= n
			}
			if rerr != .None {
				return status_num, location, location_owned, rerr
			}
			if n == 0 {
				return status_num, location, location_owned, .Closed
			}
		}
		return status_num, location, location_owned, .None
	}

	// Sem Content-Length e sem chunked: lê até o servidor fechar.
	buf: [16 * 1024]byte
	for {
		n, rerr := reader_read(&reader, buf[:])
		if n > 0 {
			if !on_chunk(user, buf[:n]) {
				return status_num, location, location_owned, .None
			}
		}
		if rerr == .Closed do break
		if rerr != .None {
			return status_num, location, location_owned, rerr
		}
		if n == 0 do break
	}
	return status_num, location, location_owned, .None
}

// Buffer de leitura com "empurra de volta": o parser precisa ler linha a linha
// e o corpo byte a byte sem perder o que já veio do socket.
Response_Reader :: struct {
	conn:       ^Conn,
	buf:        [32 * 1024]byte,
	start:      int,
	end:        int,
	user:       rawptr,
	on_chunk:   Http_Chunk_Cb,
	eof:        bool,
}

@(private="file")
reader_init :: proc(r: ^Response_Reader, c: ^Conn, user: rawptr, on_chunk: Http_Chunk_Cb) {
	r.conn = c
	r.user = user
	r.on_chunk = on_chunk
}

// Próximo byte, ou -1 no fim.
@(private="file")
reader_byte :: proc(r: ^Response_Reader) -> (b: byte, ok: bool) {
	if r.start >= r.end {
		if r.eof do return 0, false
		n, err := conn_read(r.conn, r.buf[:])
		if n <= 0 || err != .None {
			r.eof = true
			return 0, false
		}
		r.start = 0
		r.end = n
	}
	b = r.buf[r.start]
	r.start += 1
	return b, true
}

// Lê até `delim` (inclusive), devolvendo sem o delimitador.
//
// O buffer devolvido PERTENCE ao chamador (é `acc[:]`, sem cópia). Não pode
// haver `defer delete(acc)` aqui: devolver `acc[:]` depois de liberar entrega
// memória reciclada — foi assim que o status line virava `\x00\x00\f$...` e o
// `session_id` chegava corrompido no servidor.
@(private="file")
reader_read_until :: proc(r: ^Response_Reader, delim: byte) -> (line: []byte, err: Http_Error) {
	acc := make([dynamic]byte, context.allocator)
	for {
		b, ok := reader_byte(r)
		if !ok {
			if len(acc) == 0 {
				delete(acc)
				return nil, .Closed
			}
			return acc[:], .None
		}
		if b == delim do return acc[:], .None
		if len(acc) > Http_Max_Header {
			delete(acc)
			return nil, .Protocol
		}
		append(&acc, b)
	}
}

@(private="file")
reader_read :: proc(r: ^Response_Reader, out: []byte) -> (n: int, err: Http_Error) {
	if len(out) == 0 do return 0, .None
	if r.start >= r.end {
		if r.eof do return 0, .Closed
		got, rerr := conn_read(r.conn, r.buf[:])
		if got <= 0 {
			r.eof = true
			if rerr == .None do return 0, .Closed
			return 0, rerr
		}
		r.start = 0
		r.end = got
	}
	n = copy(out, r.buf[r.start:r.end])
	r.start += n
	return n, .None
}

// Lê corpo em `Transfer-Encoding: chunked`.
@(private="file")
read_chunked :: proc(r: ^Response_Reader) -> Http_Error {
	buf: [16 * 1024]byte
	for {
		size_line, err := reader_read_until(r, '\n')
		if err != .None {
			delete(size_line)
			return err
		}
		defer delete(size_line)
		text := strings.trim_space(string(size_line))
		// Extensão de chunk depois de ';' não interessa.
		if semi := strings.index_byte(text, ';'); semi >= 0 do text = text[:semi]
		size := 0
		valid := len(text) > 0
		for ch in text {
			digit := -1
			switch {
			case ch >= '0' && ch <= '9': digit = int(ch - '0')
			case ch >= 'a' && ch <= 'f': digit = int(ch - 'a') + 10
			case ch >= 'A' && ch <= 'F': digit = int(ch - 'A') + 10
			case: valid = false
			}
			if !valid do break
			size = size * 16 + digit
			if size > Http_Max_Body do return .Too_Large
		}
		if !valid do return .Protocol

		if size == 0 {
			// Trailer: linhas até a vazia.
			for {
				t, terr := reader_read_until(r, '\n')
				if terr != .None {
					delete(t)
					return terr
				}
				done_trailer := len(strings.trim_space(string(t))) == 0
				delete(t)
				if done_trailer do return .None
			}
		}

		remaining := size
		for remaining > 0 {
			want := min(len(buf), remaining)
			n, rerr := reader_read(r, buf[:want])
			if n > 0 {
				if !r.on_chunk(r.user, buf[:n]) do return .None
				remaining -= n
			}
			if rerr != .None do return rerr
			if n == 0 do return .Closed
		}

		// CRLF depois do chunk.
		crlf, cerr := reader_read_until(r, '\n')
		delete(crlf)
		if cerr != .None do return cerr
	}
}

// --- utilitários ---

// "1234" a partir de 1234.
int_to_string :: proc(v: int, allocator := context.allocator) -> string {
	buf: [24]byte
	i := len(buf)
	n := v
	negative := n < 0
	if negative do n = -n
	if n == 0 {
		i -= 1
		buf[i] = '0'
	}
	for n > 0 {
		i -= 1
		buf[i] = byte('0' + n % 10)
		n /= 10
	}
	if negative {
		i -= 1
		buf[i] = '-'
	}
	return strings.clone(string(buf[i:]), allocator)
}

// Resolve `Location` relativo contra a URL atual.
url_resolve :: proc(base: Url, location: string) -> (out: string, ok: bool) {
	// Absoluto: devolve como está.
	if strings.has_prefix(location, "http://") || strings.has_prefix(location, "https://") {
		return location, true
	}
	// Protocol-relative: //host/caminho
	if strings.has_prefix(location, "//") {
		return strings.concatenate({base.scheme, ":", location}), true
	}

	port_suffix := ""
	default_port := base.scheme == "https" ? 443 : 80
	if base.port != default_port {
		port_suffix = strings.concatenate({":", port_to_string(base.port)})
	}
	host_part := base.ipv6 ? strings.concatenate({"[", base.host, "]"}) : base.host
	origin := strings.concatenate({base.scheme, "://", host_part, port_suffix})

	if strings.has_prefix(location, "/") {
		return strings.concatenate({origin, location}), true
	}
	if strings.has_prefix(location, "?") {
		path_only := base.path
		if q := strings.index_byte(path_only, '?'); q >= 0 do path_only = path_only[:q]
		return strings.concatenate({origin, path_only, location}), true
	}

	// Relativo ao diretório atual do caminho.
	last_slash := strings.last_index_byte(base.path, '/')
	dir := base.path[:last_slash + 1]
	if last_slash < 0 do dir = "/"
	return strings.concatenate({origin, dir, location}), true
}

// Alias local: `c` é o nome do receiver em metade das funções deste arquivo,
// então `c.int(...)` não compila.
@(private="file")
c_int :: proc(v: int) -> c.int {
	return c.int(v)
}





