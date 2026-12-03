package agnt_util

// Camada de transporte do cliente HTTP: socket TCP (ou TCP + TLS), escrita da
// requisição e leitura da resposta.
//
// Separado de `http_client.odin` porque é a única parte que fala com o sistema
// operacional e com a libssl — e porque era a maior fatia do arquivo original
// (`conn_exchange` sozinho tinha 240 linhas).

import "core:c"
import "core:net"
import "core:strings"
import "core:time"

// Conexão aberta — TCP puro ou TCP + TLS.
Conn :: struct {
	sock:  net.TCP_Socket,
	tls:   SSL,
	ctx:   SSL_CTX,
	using_: bool,
	secure: bool,
}

@(private)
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

@(private)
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

@(private)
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
//
// Era uma função de 241 linhas com quatro seções e 13 `return` repetindo a mesma
// tupla de quatro valores. Cada seção virou uma função com contrato próprio;
// esta ficou sendo o que sempre foi: a ordem das quatro.
@(private)
conn_exchange :: proc(
	c: ^Conn,
	u: Url,
	req: Http_Request,
	want_location: bool,
	user: rawptr,
	on_chunk: Http_Chunk_Cb,
	out_headers: ^[dynamic]Header,
	allocator := context.allocator,
) -> (status: int, location: string, err: Http_Error) {
	if werr := conn_write_request(c, u, req); werr != .None {
		return 0, "", werr
	}

	reader: Response_Reader
	reader_init(&reader, c, user, on_chunk, allocator)

	status_num, serr := conn_read_status(&reader)
	if serr != .None {
		return 0, "", serr
	}

	loc, content_length, chunked, connection_close, herr :=
		conn_read_headers(&reader, want_location, status_num, out_headers, allocator)
	if herr != .None {
		// `loc` pode ter sido alocado antes do header que falhou: a posse sai
		// daqui para o chamador liberar.
		return 0, loc, herr
	}

	if berr := conn_read_body(&reader, req.method, status_num, content_length, chunked, connection_close, user, on_chunk); berr != .None {
		return status_num, loc, berr
	}
	return status_num, loc, .None
}

// Monta e envia a requisição. Só a escrita: quem chama já tem a conexão aberta.
//
// O buffer usa alocador próprio (não `context.temp_allocator`): o chamador pode
// ter strings vivas na arena dele — o fluxo OAuth monta o `redirect_uri` com
// `tprintf` e continua usando depois desta chamada.
@(private)
conn_write_request :: proc(c: ^Conn, u: Url, req: Http_Request) -> Http_Error {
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
		return werr
	}
	return .None
}

// Lê a linha de status (`HTTP/1.1 200 OK`) e devolve só o código.
//
// HTTP/1.0 é aceito: `http.server` do Python responde 1.0 por padrão, e um
// cliente que só falasse 1.1 trataria servidor válido como protocolo inválido.
@(private)
conn_read_status :: proc(r: ^Response_Reader) -> (status: int, err: Http_Error) {
	line, line_err := reader_read_until(r, '\n')
	if line_err != .None {
		delete(line, r.allocator)
		return 0, line_err
	}
	defer delete(line, r.allocator)
	status_line := strings.trim_right_space(string(line))
	// "HTTP/1.1 200 OK" → 200.
	//
	// HTTP/1.0 é aceito: `http.server` do Python responde 1.0 por padrão, e um
	// cliente que só fala 1.1 tratava servidor válido como protocolo inválido.
	if !strings.has_prefix(status_line, "HTTP/1.") && !strings.has_prefix(status_line, "HTTP/1") {
		return 0, .Protocol
	}
	sp := strings.index_byte(status_line, ' ')
	if sp < 0 || len(status_line) < sp + 4 {
		return 0, .Protocol
	}
	code_str := status_line[sp + 1:]
	if sp2 := strings.index_byte(code_str, ' '); sp2 > 0 {
		code_str = code_str[:sp2]
	}
	status_num := 0
	for ch in code_str {
		if ch < '0' || ch > '9' do return 0, .Protocol
		status_num = status_num * 10 + int(ch - '0')
	}
	if status_num < 100 || status_num > 599 {
		return 0, .Protocol
	}

	return status_num, .None
}

// Lê os headers de resposta até a linha em branco.
//
// Devolve o que a leitura do corpo precisa (tamanho declarado, chunked,
// `Connection: close`) e o `Location` clonado quando é redirect que interessa.
// Todos os headers vão para `out_headers`: o MCP depende de `Mcp-Session-Id` e
// `WWW-Authenticate`.
@(private)
conn_read_headers :: proc(
	r: ^Response_Reader,
	want_location: bool,
	status_num: int,
	out_headers: ^[dynamic]Header,
	allocator := context.allocator,
) -> (
	location: string,
	content_length: int,
	chunked: bool,
	connection_close: bool,
	err: Http_Error,
) {
	content_length = -1
	chunked = false
	connection_close = false
	seen_bytes := 0
	for {
		hline, herr := reader_read_until(r, '\n')
		if herr != .None {
			delete(hline, allocator)
			return location, -1, false, false, herr
		}
		defer delete(hline, allocator)
		seen_bytes += len(hline)
		if seen_bytes > Http_Max_Header {
			return location, -1, false, false, .Protocol
		}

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
					return location, -1, false, false, .Too_Large
				}
			}
			if valid do content_length = length
		case strings.equal_fold(name, "connection"):
			lowered := strings.to_lower(value, allocator)
			defer delete(lowered, allocator)
			if strings.contains(lowered, "close") do connection_close = true
		case strings.equal_fold(name, "transfer-encoding"):
			lowered := strings.to_lower(value, allocator)
			defer delete(lowered, allocator)
			if strings.contains(lowered, "chunked") {
				chunked = true
			}
		case strings.equal_fold(name, "location"):
			// Todos os headers vão para a resposta; o chamador escolhe o que usar
			// (o MCP depende de Mcp-Session-Id e WWW-Authenticate). O `Location`
			// sai alocado, com posse única, para o redirect liberar.
			if want_location && status_num >= 300 && status_num < 400 {
				if len(location) > 0 do delete(location, allocator)
				location = strings.clone(value, allocator)
			}
		}

		append(out_headers, Header {
			name  = strings.clone(name, allocator),
			value = strings.clone(value, allocator),
		})
	}

	return location, content_length, chunked, connection_close, .None
}

// Lê e entrega o corpo ao callback, conforme a delimitação que veio nos headers.
@(private)
conn_read_body :: proc(
	r: ^Response_Reader,
	method: string,
	status_num: int,
	content_length: int,
	chunked: bool,
	connection_close: bool,
	user: rawptr,
	on_chunk: Http_Chunk_Cb,
) -> Http_Error {
	// Sem corpo por definição. Não levar em conta Content-Length aqui: um
	// `Keep-Alive: timeout=...` junto de `Connection: close` deixa o servidor
	// segurando a conexão até o timeout dele, e ler os bytes "prometidos" trava.
	if status_num == 204 || status_num == 304 || method == "HEAD" {
		return .None
	}

	if chunked {
		if cerr := read_chunked(r); cerr != .None {
			return cerr
		}
		return .None
	}

	if content_length < 0 || connection_close {
		// Servidor vai fechar a conexão: ler até o fim é a delimitação mais
		// segura. Com `Connection: close`, o `Content-Length` pode estar errado
		// (ou maior que o corpo real) sem que o cliente tenha como saber antes.
		buf: [16 * 1024]byte
		for {
				n, rerr := reader_read(r, buf[:])
			if n > 0 {
				if !on_chunk(user, buf[:n]) {
					return .None
				}
			}
			if rerr == .Closed do break
			if rerr != .None {
				return rerr
			}
			if n == 0 do break
		}
		return .None
	}

	if content_length >= 0 {
		remaining := content_length
		buf: [16 * 1024]byte
		for remaining > 0 {
			want := min(len(buf), remaining)
			n, rerr := reader_read(r, buf[:want])
			if n > 0 {
				if !on_chunk(user, buf[:n]) {
					return .None
				}
				remaining -= n
			}
			if rerr != .None {
				return rerr
			}
			if n == 0 {
				return .Closed
			}
		}
		return .None
	}

	// Sem Content-Length e sem chunked: lê até o servidor fechar.
	buf: [16 * 1024]byte
	for {
		n, rerr := reader_read(r, buf[:])
		if n > 0 {
			if !on_chunk(user, buf[:n]) {
				return .None
			}
		}
		if rerr == .Closed do break
		if rerr != .None {
			return rerr
		}
		if n == 0 do break
	}
	return .None
}


// então `c.int(...)` não compila.
@(private)
c_int :: proc(v: int) -> c.int {
	return c.int(v)
}
