package agnt_util

import "core:strings"

// URL decomposta nas partes que o cliente HTTP precisa.
Url :: struct {
	scheme:   string, // "http" ou "https"
	host:     string, // sem colchetes (IPv6 vem como "::1")
	port:     int,
	path:     string, // sempre começa com "/" (inclui a query)
	// Ponta do host que é IPv6 literal, para decidir sobre colchetes no
	// header Host.
	ipv6:     bool,
}

// Decompõe "https://api.exemplo.com/v1/chat?x=1" nas suas partes.
//
// Devolve `ok = false` para qualquer coisa que o cliente não aceita: esquema
// desconhecido, host vazio, URL com credenciais embutidas (`https://user:pass@`)
// — que exigiriam suporte a Basic auth antes de serem aceitas em silêncio.
url_parse :: proc(raw: string) -> (u: Url, ok: bool) {
	rest := raw

	// Esquema: só "http" e "https" são suportados. Comparação explícita em vez
	// de aceitar qualquer prefixo — `file://` e `gopher://` não podem passar.
	if strings.has_prefix(rest, "https://") {
		u.scheme = "https"
		rest = rest[len("https://"):]
	} else if strings.has_prefix(rest, "http://") {
		u.scheme = "http"
		rest = rest[len("http://"):]
	} else {
		return {}, false
	}

	// Autoridade termina no primeiro '/', '?' ou '#'.
	auth_end := strings.index_any(rest, "/?#")
	authority := rest
	tail := ""
	if auth_end >= 0 {
		authority = rest[:auth_end]
		tail = rest[auth_end:]
	}

	if len(authority) == 0 do return {}, false
	// Credenciais embutidas: recusar, não ignorar.
	if strings.contains(authority, "@") do return {}, false

	host_part := authority
	port_part := ""
	if strings.has_prefix(authority, "[") {
		// IPv6 literal: [::1]:8080
		close_idx := strings.index_byte(authority, ']')
		if close_idx < 0 do return {}, false
		host_part = authority[1:close_idx]
		u.ipv6 = true
		after := authority[close_idx + 1:]
		if len(after) > 0 {
			if !strings.has_prefix(after, ":") do return {}, false
			port_part = after[1:]
		}
	} else if strings.contains(authority, ":") {
		colon := strings.last_index_byte(authority, ':')
		host_part = authority[:colon]
		port_part = authority[colon + 1:]
	}

	if len(host_part) == 0 do return {}, false

	u.host = host_part
	u.port = u.scheme == "https" ? 443 : 80
	if len(port_part) > 0 {
		p := 0
		for ch in port_part {
			if ch < '0' || ch > '9' do return {}, false
			p = p * 10 + int(ch - '0')
			if p > 65535 do return {}, false
		}
		if p == 0 do return {}, false
		u.port = p
	}

	// Fragmento não vai para o servidor.
	if hash := strings.index_byte(tail, '#'); hash >= 0 do tail = tail[:hash]

	if len(tail) == 0 {
		u.path = "/"
	} else if tail[0] == '?' {
		// "http://host?x=1" → path "/" + query.
		u.path = strings.concatenate({"/", tail})
	} else {
		u.path = tail
	}

	return u, true
}

// Host como aparece no header `Host:` — IPv6 literal precisa de colchetes.
url_host_header :: proc(u: Url, allocator := context.allocator) -> string {
	with_brackets := u.ipv6 ? strings.concatenate({"[", u.host, "]"}, allocator) : u.host
	default_port := u.scheme == "https" ? 443 : 80
	if u.port == default_port do return with_brackets
	// `port_to_string` aloca; o resultado só é usado pela concatenação abaixo.
	// Sem o delete, cada requisição vazava 5 bytes (medido com o leak
	// detector do `odin test`).
	port_str := port_to_string(u.port)
	defer delete(port_str)
	if u.ipv6 {
		return strings.concatenate({with_brackets, ":", port_str}, allocator)
	}
	return strings.concatenate({u.host, ":", port_str}, allocator)
}

// "8080" a partir de 8080, sem passar por fmt (que aloca).
port_to_string :: proc(port: int) -> string {
	buf: [8]byte
	i := len(buf)
	p := port
	if p == 0 {
		i -= 1
		buf[i] = '0'
	}
	for p > 0 {
		i -= 1
		buf[i] = byte('0' + p % 10)
		p /= 10
	}
	// Cópia: `buf` é local. Quem chama é dono do resultado e deve liberar.
	out := make([]byte, len(buf) - i)
	copy(out, buf[i:])
	return string(out)
}
