package agnt_util

// TLS do agnt via mbedTLS 3.x, linkado estaticamente.
//
// A ponte em C (`vendor/tls/tls_mbedtls.c`) esconde os structs do mbedTLS e
// expõe um handle opaco. O Odin não precisa acompanhar a ABI interna da
// biblioteca, e o binário final não depende de libssl/libcrypto em runtime.

import "core:c"
import "core:strings"

foreign import agnt_tls "../../build/libagnt_tls.a"

// Bundle de CAs embutido: o binário estático não depende de /etc/ssl/certs.
CA_BUNDLE :: #load("../../vendor/ca/ca-certificates.crt")

foreign agnt_tls {
	// `ca_path` nulo/vazio usa o bundle do sistema. `err` recebe uma mensagem
	// terminada em NUL quando o retorno é NULL/-1.
	agnt_tls_connect     :: proc(fd: c.int, host: cstring, ca_path: cstring, err: [^]u8, err_len: c.size_t) -> rawptr ---
	agnt_tls_connect_pem :: proc(fd: c.int, host: cstring, ca_pem: [^]u8, ca_len: c.size_t, err: [^]u8, err_len: c.size_t) -> rawptr ---
	agnt_tls_read    :: proc(handle: rawptr, buf: rawptr, len: c.size_t, err: [^]u8, err_len: c.size_t) -> c.int ---
	agnt_tls_write   :: proc(handle: rawptr, buf: rawptr, len: c.size_t, err: [^]u8, err_len: c.size_t) -> c.int ---
	agnt_tls_close   :: proc(handle: rawptr) ---
}

// O mbedTLS é parte do link; se o binário subiu, o HTTPS está disponível.
tls_available :: proc() -> bool {
	return true
}

// O mbedTLS verifica o nome do servidor em `mbedtls_ssl_set_hostname`.
tls_name_check_ready :: proc() -> bool {
	return true
}

tls_problem :: proc() -> string {
	return ""
}

// Mantido para os chamadores existentes; as mensagens detalhadas agora vêm
// pelo buffer de erro de cada operação.
tls_last_error :: proc(allocator := context.allocator) -> string {
	return strings.clone("erro TLS", allocator)
}
