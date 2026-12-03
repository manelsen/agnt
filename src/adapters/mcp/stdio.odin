package mcp

import "core:fmt"
import "core:os"
import "core:sync"
import "core:thread"
import "core:strings"
import "core:sys/linux"

// Leitura do stdout do servidor (transporte stdio).
//
// A thread leitora é dona exclusiva de `stdout` e `buffer`; é ela quem casa
// resposta com `id` e acorda quem espera. Nenhuma outra thread toca nesses
// campos.

// Espera o pipe ter dados (ou EOF) sem gastar CPU. `timeout_ms` limita a
// espera para que `reader_stop` seja observado. Faz polling porque o core:os
// não expõe leitura com timeout; o custo é zero quando há dados.
@(private)
wait_readable :: proc(s: ^Server, timeout_ms: i32) -> (ready: bool, err: os.Error) {
    if s.stdout == nil do return false, nil
    fd := linux.Fd(os.fd(s.stdout))
    fds := []linux.Poll_Fd{ {fd = fd, events = {.IN, .HUP}} }
    n, errno := linux.poll(fds, timeout_ms)
    for errno == .EINTR {
        n, errno = linux.poll(fds, timeout_ms)
    }
    if errno != nil do return false, os.General_Error.Invalid_File
    if n <= 0 do return false, nil // tempo limite: sem dados ainda
    events := fds[0].revents
    if events >= {.IN} do return true, nil
    if events >= {.HUP} do return false, os.General_Error.Broken_Pipe
    return false, nil
}

// --- thread leitora (transporte stdio) ---
//
// Dona exclusiva de `stdout` e `buffer`. Lê linhas, casa respostas pelo `id`
// e acorda a thread que espera. Notificações e requisições do servidor são
// tratadas aqui mesmo.
@(private)
reader_loop :: proc(t: ^thread.Thread) {
    s := cast(^Server)t.data

    for {
        if s.reader_stop do return

        // Já existe uma linha inteira no buffer?
        line: string
        had_line := false
        if idx := slice_index_byte(s.buffer[:], '\n'); idx >= 0 {
            line = strings.clone(string(s.buffer[:idx]), s.allocator)
            remaining := len(s.buffer) - idx - 1
            if remaining > 0 do copy(s.buffer[:], s.buffer[idx + 1:])
            resize(&s.buffer, remaining)
            had_line = true
        }

        if !had_line {
            // Bloqueia de verdade: `poll` só acorda quando há dados, EOF ou o
            // tempo limite (para checar `reader_stop`). Nada de polling de 2 ms.
            ready, wait_err := wait_readable(s, READER_WAIT)
            if wait_err != nil {
                // O filho fechou a ponta de escrita: EOF definitivo.
                mark_dead(s, "o servidor MCP encerrou a conexão")
                return
            }
            if !ready do continue // tempo limite: volta a checar reader_stop

            tmp: [4096]byte
            n, read_err := os.read(s.stdout, tmp[:])
            if n > 0 do append(&s.buffer, ..tmp[:n])
            if read_err != nil || n == 0 {
                mark_dead(s, "o servidor MCP encerrou a conexão")
                return
            }
            continue
        }

        if len(strings.trim_space(line)) == 0 {
            delete(line, s.allocator)
            continue
        }

        // A linha crua pertence a quem espera pela resposta (é lá que ela será
        // decodificada); aqui só inspecionamos `id`/`method`.
        msg, decoded := rpc_decode(line, s.allocator)
        if !decoded {
            delete(line, s.allocator)
            continue
        }

        if m, is_request := msg.method.?; is_request {
            // Requisição do servidor (sampling/roots): recusa sem travar.
            reply := rpc_encode_error(msg.id, .Method_NotFound, fmt.tprintf("método '%s' não suportado pelo cliente", m), s.allocator)
            write_raw(s, reply)
            delete(reply, s.allocator)
            rpc_message_destroy(&msg, s.allocator)
            delete(line, s.allocator)
            continue
        }

        if id, has_id := msg.id.?; has_id {
            // Publica a linha e acorda o waiter DENTRO do lock: assim o
            // waiter só libera o `Pending` depois que a leitora terminou.
            sync.mutex_lock(&s.pending_lock)
            pending := s.pending[id] or_else nil
            if pending != nil {
                delete_key(&s.pending, id)
                pending.line = line
                pending.ready = true
                sync.sema_post(&pending.done)
            }
            sync.mutex_unlock(&s.pending_lock)

            rpc_message_destroy(&msg, s.allocator)

            if pending == nil {
                // Resposta atrasada de uma requisição já abandonada.
                delete(line, s.allocator)
            }
            continue
        }

        // Notificação do servidor: nada a fazer.
        rpc_message_destroy(&msg, s.allocator)
        delete(line, s.allocator)
    }
}
