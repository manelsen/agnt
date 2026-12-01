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
