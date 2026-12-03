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
//
// --- divisão em camadas (rodada 31) ---
//
// O arquivo tinha 834 linhas e três camadas: API (montagem do request/response),
// transporte (socket + TLS) e leitura de corpo (Content-Length/chunked). Agora
// cada camada tem arquivo próprio:
//
//   http_client.odin  API pública: tipos, `http_do`, `http_do_stream`
//   http_conn.odin    transporte: `Conn`, `conn_open/read/write/exchange`
//   http_body.odin    leitura de corpo: `Response_Reader`, chunked
//   http_util.odin    utilitários: `url_resolve`, `int_to_string`, `c_int`

import "core:mem"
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
	Tls_Unavailable,    // TLS não linkado e a URL é https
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
	status:    int,
	headers:   []Header, // todos os headers da resposta final, com strings clonadas
	body:      []byte,
	// Alocador que criou corpo, headers e as strings deles. Guardado para que
	// `http_response_destroy` libere com o mesmo, sem depender do
	// `context.allocator` de quem chama.
	allocator: mem.Allocator,
}

// Libera as strings de um array dinâmico de headers e o próprio array.
headers_destroy :: proc(headers: ^[dynamic]Header, allocator := context.allocator) {
	for h in headers^ {
		delete(h.name, allocator)
		delete(h.value, allocator)
	}
	delete(headers^)
	headers^ = nil
}

// Libera corpo e headers com o alocador que os criou. Quem recebe uma
// `Http_Response` deve chamar isto — `delete` no corpo sozinho deixaria os
// nomes e valores dos headers vazando.
http_response_destroy :: proc(resp: ^Http_Response) {
	allocator := resp.allocator
	// Resposta zero (devolvida em erro) não tem alocador gravado: os slices são
	// vazios e qualquer alocador serve para o no-op.
	if allocator.procedure == nil do allocator = context.allocator

	delete(resp.body, allocator)
	for h in resp.headers {
		delete(h.name, allocator)
		delete(h.value, allocator)
	}
	delete(resp.headers, allocator)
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
		// A leitura parou no teto, mas os headers da resposta já estão
		// alocados: ninguém mais os recebe.
		http_response_destroy(&resp)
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
	url_owned := false
	defer if url_owned do delete(url, allocator)
	redirects := 0

	for {
		u, ok := url_parse(url, allocator)
		if !ok {
			return {}, .Bad_Url
		}
		defer url_destroy(&u, allocator)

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
		headers_out.allocator = allocator
		// `location` sai com posse única de `conn_exchange`, mesmo em erro.
		status, location, rerr := conn_exchange(&conn, u, req, !opts.no_redirect, user, on_chunk, &headers_out, allocator)
		conn_close(&conn)

		if rerr != .None {
			delete(location, allocator)
			headers_destroy(&headers_out, allocator)
			return {}, rerr
		}

		if status >= 300 && status < 400 && len(location) > 0 && !opts.no_redirect {
			redirects += 1
			if redirects > Http_Max_Redirects {
				delete(location, allocator)
				headers_destroy(&headers_out, allocator)
				return {}, .Too_Many_Redirects
			}
			next, resolve_ok := url_resolve(u, location, allocator)
			delete(location, allocator)
			// O hop de redirect não transfere `headers_out` para `resp`.
			headers_destroy(&headers_out, allocator)
			if !resolve_ok {
				return {}, .Protocol
			}
			// 303 (e 301/302 por convenção) transformam POST em GET.
			if status == 303 || ((status == 301 || status == 302) && req.method != "GET") {
				req.method = "GET"
				req.body = ""
			}
			if url_owned do delete(url, allocator)
			url = next
			url_owned = true
			continue
		}

		delete(location, allocator)
		resp.status = status
		resp.headers = headers_out[:]
		resp.allocator = allocator
		return resp, .None
	}
}
