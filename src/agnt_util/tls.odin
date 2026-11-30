package agnt_util

// TLS via carregamento dinâmico de libssl/libcrypto.
//
// Por que `dlopen` e não `foreign import "system:ssl"`:
//
//   - `system:ssl` obriga quem compila o agnt a ter os headers do OpenSSL
//     instalados, e o binário passa a depender de `libssl.so.3` na máquina de
//     destino — mais um acoplamento de runtime, como o `ldd` já mostra para
//     sqlite.
//   - Com `dlopen`, o agnt compila e roda em máquina sem OpenSSL: só `https`
//     deixa de funcionar, com mensagem clara, em vez de o programa não iniciar.
//
// O custo é não ter checagem em tempo de compilação: um símbolo renomeado vira
// `nil`. Mitigação: `tls_load` valida todos os símbolos de uma vez, uma única
// vez (com cache), para o erro ser previsível e diagnosticável.

import "core:c"
import "core:dynlib"
import "core:strings"
import "core:sync"

SSL_CTX    :: distinct rawptr
SSL        :: distinct rawptr
SSL_METHOD :: distinct rawptr
X509_VERIFY_PARAM :: distinct rawptr

Ssl_Lib :: struct {
	lib: dynlib.Library,
	crypto: dynlib.Library, // os X509_VERIFY_PARAM vivem em libcrypto

	TLS_client_method:                proc() -> SSL_METHOD,
	SSL_CTX_new:                      proc(method: SSL_METHOD) -> SSL_CTX,
	SSL_CTX_free:                     proc(ctx: SSL_CTX),
	SSL_CTX_set_default_verify_paths: proc(ctx: SSL_CTX) -> c.int,
	SSL_CTX_set_verify:               proc(ctx: SSL_CTX, mode: c.int, cb: rawptr),
	SSL_new:                          proc(ctx: SSL_CTX) -> SSL,
	SSL_free:                         proc(ssl: SSL),
	SSL_set_fd:                       proc(ssl: SSL, fd: c.int) -> c.int,
	SSL_ctrl:                         proc(ssl: SSL, cmd: c.int, larg: c.long, parg: rawptr) -> c.long,
	SSL_connect:                      proc(ssl: SSL) -> c.int,
	SSL_read:                         proc(ssl: SSL, buf: rawptr, num: c.int) -> c.int,
	SSL_write:                        proc(ssl: SSL, buf: rawptr, num: c.int) -> c.int,
	SSL_get_error:                    proc(ssl: SSL, ret: c.int) -> c.int,
	SSL_get_verify_result:            proc(ssl: SSL) -> c.long,
	ERR_get_error:                    proc() -> c.ulong,
	// Verificação de NOME do certificado. `SSL_VERIFY_PEER` sozinho não faz
	// isso: sem `set1_host`, qualquer CA do sistema vale para qualquer domínio.
	// (Só `set1_host`: `set_hostflags` não é usado — ver a nota em
	// `http_client.odin` sobre `NO_PARTIAL_WILDCARDS`.)
	SSL_get0_param:                   proc(ssl: SSL) -> X509_VERIFY_PARAM,
	X509_VERIFY_PARAM_set1_host:      proc(param: X509_VERIFY_PARAM, name: cstring, name_len: c.size_t) -> c.int,
	// Opcionais: só alimentam mensagens de erro.
	ERR_error_string_n:               proc(e: c.ulong, buf: [^]u8, len: c.size_t),
	OPENSSL_init_ssl:                 proc(opts: u64, settings: rawptr) -> c.int,
}

// Constantes de `ssl.h` (ABI estável em 1.1 e 3.x).
SSL_VERIFY_PEER              :: 0x01
SSL_CTRL_SET_TLSEXT_HOSTNAME :: 55
TLSEXT_NAMETYPE_host_name    :: 0
SSL_ERROR_NONE               :: 0
SSL_ERROR_ZERO_RETURN        :: 6
SSL_ERROR_SSL                :: 1
SSL_ERROR_WANT_READ          :: 2
SSL_ERROR_WANT_WRITE         :: 3
SSL_ERROR_SYSCALL            :: 5

ssl_state: struct {
	loaded:    bool,
	attempted: bool,
	lib:       Ssl_Lib,
	problem:   string, // por que não carregou; válido quando !loaded
}

ssl_state_mutex: sync.Mutex

// Carrega libssl uma única vez, sob lock. Devolve `false` quando o sistema não
// tem OpenSSL; `tls_problem()` diz o motivo. Chamadas seguintes não retentam.
tls_load :: proc() -> bool {
	sync.mutex_lock(&ssl_state_mutex)
	defer sync.mutex_unlock(&ssl_state_mutex)

	if ssl_state.attempted {
		return ssl_state.loaded
	}
	ssl_state.attempted = true

	// Nomes usuais: 3 (Debian/Ubuntu atuais), 1.1 e 1.0, mais o genérico.
	names := []string{"libssl.so.3", "libssl.so.1.1", "libssl.so", "libssl.so.1.0.0"}
	loaded_lib: dynlib.Library
	found := false
	for name in names {
		if lib, ok := dynlib.load_library(name); ok {
			loaded_lib = lib
			found = true
			break
		}
	}
	if !found {
		ssl_state.problem = "libssl não encontrada (instale openssl, ou use um endpoint http://)"
		return false
	}

	// libcrypto deixa de ser opcional: os X509_VERIFY_PARAM (verificação de
	// NOME do certificado) vivem nela. Sem eles, `https` não pode ser seguro.
	crypto_lib: dynlib.Library
	crypto_ok := false
	crypto_names := []string{"libcrypto.so.3", "libcrypto.so.1.1", "libcrypto.so"}
	for name in crypto_names {
		if clib, ok := dynlib.load_library(name); ok {
			crypto_lib = clib
			crypto_ok = true
			break
		}
	}
	if !crypto_ok {
		ssl_state.problem = "libcrypto não encontrada (necessária para verificar o nome do certificado)"
		dynlib.unload_library(loaded_lib)
		return false
	}

	lib := &ssl_state.lib
	lib.lib = loaded_lib
	lib.crypto = crypto_lib

	missing := ""
	// Liga um símbolo obrigatório ao campo correspondente.
	bind :: proc(lib: ^Ssl_Lib, name: string, dest: ^rawptr) -> bool {
		ptr, found_sym := dynlib.symbol_address(lib.lib, name)
		if !found_sym || ptr == nil {
			return false
		}
		dest^ = ptr
		return true
	}

	required := [?]struct {
		name: string,
		dest: ^rawptr,
	}{
		{"TLS_client_method",                field_ptr(&lib.TLS_client_method)},
		{"SSL_CTX_new",                      field_ptr(&lib.SSL_CTX_new)},
		{"SSL_CTX_free",                     field_ptr(&lib.SSL_CTX_free)},
		{"SSL_CTX_set_default_verify_paths", field_ptr(&lib.SSL_CTX_set_default_verify_paths)},
		{"SSL_CTX_set_verify",               field_ptr(&lib.SSL_CTX_set_verify)},
		{"SSL_new",                          field_ptr(&lib.SSL_new)},
		{"SSL_free",                         field_ptr(&lib.SSL_free)},
		{"SSL_set_fd",                       field_ptr(&lib.SSL_set_fd)},
		{"SSL_ctrl",                         field_ptr(&lib.SSL_ctrl)},
		{"SSL_connect",                      field_ptr(&lib.SSL_connect)},
		{"SSL_read",                         field_ptr(&lib.SSL_read)},
		{"SSL_write",                        field_ptr(&lib.SSL_write)},
		{"SSL_get_error",                    field_ptr(&lib.SSL_get_error)},
		{"SSL_get_verify_result",            field_ptr(&lib.SSL_get_verify_result)},
		{"ERR_get_error",                    field_ptr(&lib.ERR_get_error)},
	}

	for entry in required {
		if !bind(lib, entry.name, entry.dest) {
			missing = entry.name
			break
		}
	}

	// Símbolos de verificação de nome: `SSL_get0_param` vem de libssl, os
	// X509_* de libcrypto.
	if len(missing) == 0 {
		name_checks := [?]struct {
			name:       string,
			dest:       ^rawptr,
			from_crypto: bool,
		}{
			{"SSL_get0_param", field_ptr(&lib.SSL_get0_param), false},
			{"X509_VERIFY_PARAM_set1_host", field_ptr(&lib.X509_VERIFY_PARAM_set1_host), true},
		}
		for entry in name_checks {
			source := entry.from_crypto ? crypto_lib : loaded_lib
			ptr, found_sym := dynlib.symbol_address(source, entry.name)
			if !found_sym || ptr == nil {
				missing = entry.name
				break
			}
			entry.dest^ = ptr
		}
	}

	if len(missing) > 0 {
		ssl_state.problem = strings.concatenate({"símbolo ausente em libssl/libcrypto: ", missing})
		dynlib.unload_library(loaded_lib)
		dynlib.unload_library(crypto_lib)
		return false
	}

	// Opcionais: ausência não impede o TLS, só piora a mensagem de erro.
	if ptr, ok := dynlib.symbol_address(loaded_lib, "ERR_error_string_n"); ok {
		lib.ERR_error_string_n = cast(proc(e: c.ulong, buf: [^]u8, len: c.size_t))ptr
	}
	if ptr, ok := dynlib.symbol_address(loaded_lib, "OPENSSL_init_ssl"); ok {
		lib.OPENSSL_init_ssl = cast(proc(opts: u64, settings: rawptr) -> c.int)ptr
		// Inicialização global do OpenSSL 3 (idempotente; no 1.1 é no-op).
		lib.OPENSSL_init_ssl(0, nil)
	}

	ssl_state.loaded = true
	return true
}

// Converte o endereço de um campo do struct (que é um proc) para `^rawptr`,
// que é o que `bind` preenche. Cada campo tem uma assinatura diferente, então
// não há como fazer isso genericamente sem apagar o tipo.
field_ptr :: proc(field: ^$T) -> ^rawptr {
	return cast(^rawptr)field
}

// Diz se `https://` está disponível nesta máquina.
tls_available :: proc() -> bool {
	return tls_load()
}

// Diz se os símbolos que implementam a verificação de NOME do certificado
// foram resolvidos. `tls_load()` já falha quando faltam, então isto é só uma
// forma de o teste observar o requisito sem acessar estado interno.
tls_name_check_ready :: proc() -> bool {
	if !tls_load() do return false
	return ssl_state.lib.SSL_get0_param != nil &&
		ssl_state.lib.X509_VERIFY_PARAM_set1_host != nil
}

// Motivo pelo qual o TLS não está disponível, ou "" se está.
tls_problem :: proc() -> string {
	tls_load()
	return ssl_state.problem
}

// Erro legível do último erro do OpenSSL.
tls_last_error :: proc(allocator := context.allocator) -> string {
	if !ssl_state.loaded do return "TLS indisponível"
	code := ssl_state.lib.ERR_get_error()
	if code == 0 do return "erro TLS sem detalhe"
	buf: [256]u8
	if ssl_state.lib.ERR_error_string_n == nil {
		return "erro TLS (sem ERR_error_string_n)"
	}
	ssl_state.lib.ERR_error_string_n(code, &buf[0], len(buf))
	n := strings.index_byte(string(buf[:]), 0)
	if n < 0 do n = len(buf)
	return strings.clone(string(buf[:n]), allocator)
}
