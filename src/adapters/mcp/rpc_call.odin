package mcp

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:strings"

// Requisição JSON-RPC no transporte stdio: correlacionar por `id`, escrever a
// linha, esperar a thread leitora entregar, tratar morte do processo.
//
// O transporte HTTP não usa este arquivo: lá cada chamada já é independente.

// Índice do primeiro `needle` em `data` (-1 se não houver).
@(private)
slice_index_byte :: proc(data: []byte, needle: byte) -> int {
    for b, i in data {
        if b == needle do return i
    }
    return -1
}
// Marca o servidor como morto e acorda todos os que esperam por resposta.
@(private)
mark_dead :: proc(s: ^Server, reason: string) {
    sync.mutex_lock(&s.error_lock)
    // O motivo é clonado com o alocador do Server (thread-safe): a leitora
    // aloca e a thread principal libera no destroy.
    if len(s.dead_reason) == 0 do s.dead_reason = strings.clone(reason, s.allocator)
    s.dead = true
    s.alive = false
    sync.mutex_unlock(&s.error_lock)

    sync.mutex_lock(&s.pending_lock)
    for _, pending in s.pending {
        sync.sema_post(&pending.done)
    }
    clear(&s.pending)
    sync.mutex_unlock(&s.pending_lock)
}
// Escreve uma linha no stdin com exclusão mútua (linhas não podem intercalar).
@(private)
write_raw :: proc(s: ^Server, line: string) -> bool {
    if s == nil || s.stdin == nil do return false
    sync.mutex_lock(&s.write_lock)
    defer sync.mutex_unlock(&s.write_lock)

    data := transmute([]byte)line
    written := 0
    for written < len(data) {
        n, err := os.write(s.stdin, data[written:])
        if err != nil || n <= 0 {
            set_error(s, fmt.tprintf("falha ao escrever no servidor (%v)", err))
            return false
        }
        written += n
    }
    return true
}
// Envia uma requisição e devolve o `result`.
//
// Seguro para várias threads no transporte stdio: a requisição é registrada
// numa tabela de pendentes e a thread leitora entrega a resposta do `id`
// correspondente. No transporte HTTP cada chamada já é independente.
@(private)
server_request :: proc(s: ^Server, method: string, params: Maybe(json.Value)) -> (result: json.Value, ok: bool) {
    if s == nil || !s.alive do return nil, false

    sync.mutex_lock(&s.id_lock)
    id := s.next_id
    s.next_id += 1
    sync.mutex_unlock(&s.id_lock)

    line, encoded := rpc_encode_request(id, method, params)
    if !encoded {
        set_error(s, "falha ao montar a requisição JSON-RPC")
        return nil, false
    }
    defer delete(line)
    when #config(DEBUG_RPC, false) { fmt.printf("[DBG rpc] id=%d %s\n", id, line) }

    // Streamable HTTP: cada mensagem é um POST, a resposta vem no mesmo ciclo.
    if s.transport == .Streamable_HTTP {
        msg, handled := http_rpc(s, line)
        if !handled do return nil, false
        return finish_response(s, &msg)
    }

    // stdio: registra o pendente ANTES de escrever; a resposta pode chegar
    // antes de voltarmos da escrita.
    pending := new(Pending, s.allocator)

    sync.mutex_lock(&s.pending_lock)
    if s.dead {
        sync.mutex_unlock(&s.pending_lock)
        free(pending, s.allocator)
        return nil, false
    }
    s.pending[id] = pending
    sync.mutex_unlock(&s.pending_lock)

    if !write_raw(s, line) {
        sync.mutex_lock(&s.pending_lock)
        delete_key(&s.pending, id)
        sync.mutex_unlock(&s.pending_lock)
        free(pending, s.allocator)
        return nil, false
    }

    if !sync.sema_wait_with_timeout(&pending.done, REQUEST_TIMEOUT) {
        // O timeout pode competir com a entrega: a leitora marca `ready` e
        // faz `sema_post` DENTRO do lock. Tomar o lock aqui garante que ela
        // terminou antes de qualquer leitura ou free.
        sync.mutex_lock(&s.pending_lock)
        ready := pending.ready
        if !ready do delete_key(&s.pending, id)
        response_line := pending.line
        sync.mutex_unlock(&s.pending_lock)

        free(pending, s.allocator)
        if !ready {
            if len(response_line) > 0 do delete(response_line, s.allocator)
            set_error(s, "tempo esgotado esperando resposta do servidor MCP")
            return nil, false
        }
        // A resposta chegou no limite: entrega normal.
        return decode_line(s, response_line)
    }

    response_line := pending.line
    // O `sema_post` acontece dentro do lock; adquirir e soltar aqui espera a
    // leitora sair dele. Depois disso ela não toca mais no `Pending`.
    sync.mutex_lock(&s.pending_lock)
    sync.mutex_unlock(&s.pending_lock)
    free(pending, s.allocator)
    return decode_line(s, response_line)
}
// Decodifica a linha entregue pela leitora e libera a posse com o alocador do
// Server em TODOS os caminhos. Linha vazia é o sinal de servidor morto.
@(private="file")
decode_line :: proc(s: ^Server, line: string) -> (result: json.Value, ok: bool) {
    defer if len(line) > 0 do delete(line, s.allocator)

    if len(line) == 0 {
        sync.mutex_lock(&s.error_lock)
        reason := len(s.dead_reason) > 0 ? strings.clone(s.dead_reason, s.allocator) : ""
        sync.mutex_unlock(&s.error_lock)
        defer if len(reason) > 0 do delete(reason, s.allocator)
        if len(reason) > 0 {
            set_error(s, reason)
        } else {
            set_error(s, "servidor MCP encerrou a conexão")
        }
        return nil, false
    }

    msg, decoded := rpc_decode(line, s.allocator)
    if !decoded {
        set_error(s, "resposta inválida do servidor MCP")
        return nil, false
    }
    return finish_response(s, &msg)
}
// Converte uma mensagem de resposta em `result`, registrando erros do servidor.
@(private="file")
finish_response :: proc(s: ^Server, msg: ^RPC_Message) -> (result: json.Value, ok: bool) {
    if err_value, has_error := msg.error.?; has_error {
        set_error(s, fmt.tprintf("erro do servidor: %s (código %d)", err_value.message, err_value.code))
        rpc_message_destroy(msg, s.allocator)
        return nil, false
    }

    result, _ = msg.result.?
    // `msg` deixa de ser dono do resultado a partir daqui.
    msg.result = nil
    rpc_message_destroy(msg, s.allocator)
    return result, true
}
// Envia uma notificação (sem `id`), por qualquer transporte.
@(private)
server_send_notification :: proc(s: ^Server, line: string) -> bool {
    if s == nil || !s.alive do return false
    if s.transport == .Streamable_HTTP do return http_notify(s, line)
    return write_raw(s, line)
}
