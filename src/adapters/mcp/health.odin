package mcp

import "core:sync"
import "core:strings"

// Estado de saúde do servidor: último erro, com exclusão mútua.
// `last_error` é escrito por todas as threads (tools paralelas) e lido por
// qualquer uma — o mutex existe só por causa disso.

// Registra o motivo da última falha, com exclusão mútua: em tools paralelas
// várias threads leem e escrevem este campo.
@(private)
set_error :: proc(s: ^Server, msg: string) {
    sync.mutex_lock(&s.error_lock)
    if len(s.last_error) > 0 do delete(s.last_error, s.allocator)
    s.last_error = strings.clone(msg, s.allocator)
    sync.mutex_unlock(&s.error_lock)
}
// Compat com o nome antigo.
@(private)
server_set_error :: proc(s: ^Server, msg: string) {
    set_error(s, msg)
}
// Último erro do servidor (cópia: quem chama libera com o alocador do
// chamador). Só leitura. `s.last_error` pertence ao Server (heap, thread-safe);
// a cópia devolvida usa `context.allocator` para que main/tools/testes a
// liberem sem precisar consultar o alocador interno.
server_last_error :: proc(s: ^Server) -> string {
    if s == nil do return ""
    sync.mutex_lock(&s.error_lock)
    defer sync.mutex_unlock(&s.error_lock)
    return len(s.last_error) > 0 ? strings.clone(s.last_error, context.allocator) : ""
}

// Quanto tempo o leitor dorme antes de reavaliar `reader_stop`.
READER_WAIT :: 200 // ms
