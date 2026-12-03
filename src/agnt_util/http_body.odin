package agnt_util

// Camada de leitura de corpo: buffer com "empurra de volta", linha a linha e
// byte a byte, e `Transfer-Encoding: chunked`.
//
// Está separada do transporte porque é a parte que erra com servidor malformado
// (chunk sem terminador, tamanho não numérico) e precisa de teste próprio.

import "core:mem"
import "core:strings"

// Buffer de leitura com "empurra de volta": o parser precisa ler linha a linha
// e o corpo byte a byte sem perder o que já veio do socket.
Response_Reader :: struct {
	conn:       ^Conn,
	buf:        [32 * 1024]byte,
	start:      int,
	end:        int,
	user:       rawptr,
	on_chunk:   Http_Chunk_Cb,
	allocator:  mem.Allocator,
	eof:        bool,
}

@(private)
reader_init :: proc(r: ^Response_Reader, c: ^Conn, user: rawptr, on_chunk: Http_Chunk_Cb, allocator := context.allocator) {
	r.conn = c
	r.user = user
	r.on_chunk = on_chunk
	r.allocator = allocator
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
@(private)
reader_read_until :: proc(r: ^Response_Reader, delim: byte) -> (line: []byte, err: Http_Error) {
	acc := make([dynamic]byte, r.allocator)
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

@(private)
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
@(private)
read_chunked :: proc(r: ^Response_Reader) -> Http_Error {
	buf: [16 * 1024]byte
	for {
		size_line, err := reader_read_until(r, '\n')
		if err != .None {
			delete(size_line, r.allocator)
			return err
		}
		defer delete(size_line, r.allocator)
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
					delete(t, r.allocator)
					return terr
				}
				done_trailer := len(strings.trim_space(string(t))) == 0
				delete(t, r.allocator)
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
		delete(crlf, r.allocator)
		if cerr != .None do return cerr
	}
}
