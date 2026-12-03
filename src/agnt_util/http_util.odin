package agnt_util

// Utilitários sem estado do cliente HTTP: conversão de inteiro e resolução de
// `Location` relativo. (`c_int` fica em http_conn.odin: só o transporte fala
// com a libssl.)

import "core:strings"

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

// Resolve `Location` contra a URL atual.
//
// Todo retorno pertence ao chamador, inclusive o ramo absoluto: o buffer do
// builder é devolvido por `strings.to_string` sem `builder_destroy`, e o clone
// do absoluto é liberado com `delete(out, allocator)`. Devolver `location`
// emprestado no ramo absoluto transformava o `delete` do redirect num
// use-after-free na iteração seguinte.
url_resolve :: proc(base: Url, location: string, allocator := context.allocator) -> (out: string, ok: bool) {
	// Absoluto: cópia própria.
	if strings.has_prefix(location, "http://") || strings.has_prefix(location, "https://") {
		return strings.clone(location, allocator), true
	}

	sb := strings.builder_make(allocator)
	// Protocol-relative: //host/caminho
	if strings.has_prefix(location, "//") {
		strings.write_string(&sb, base.scheme)
		strings.write_string(&sb, ":")
		strings.write_string(&sb, location)
		return strings.to_string(sb), true
	}

	strings.write_string(&sb, base.scheme)
	strings.write_string(&sb, "://")
	if base.ipv6 {
		strings.write_string(&sb, "[")
		strings.write_string(&sb, base.host)
		strings.write_string(&sb, "]")
	} else {
		strings.write_string(&sb, base.host)
	}
	default_port := base.scheme == "https" ? 443 : 80
	if base.port != default_port {
		strings.write_byte(&sb, ':')
		port_str := port_to_string(base.port, allocator)
		strings.write_string(&sb, port_str)
		delete(port_str, allocator)
	}

	if strings.has_prefix(location, "/") {
		strings.write_string(&sb, location)
		return strings.to_string(sb), true
	}
	if strings.has_prefix(location, "?") {
		path_only := base.path
		if q := strings.index_byte(path_only, '?'); q >= 0 do path_only = path_only[:q]
		strings.write_string(&sb, path_only)
		strings.write_string(&sb, location)
		return strings.to_string(sb), true
	}

	// Relativo ao diretório atual do caminho.
	last_slash := strings.last_index_byte(base.path, '/')
	dir := base.path[:last_slash + 1]
	if last_slash < 0 do dir = "/"
	strings.write_string(&sb, dir)
	strings.write_string(&sb, location)
	return strings.to_string(sb), true
}
