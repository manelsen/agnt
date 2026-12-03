package mcp

import "base:runtime"
import "core:os"
import "core:thread"
import "core:strings"

// Ciclo de vida do servidor MCP: subir processo, handshake, parar, destruir.
// Um `Server` nasce em `server_start` e morre em `server_destroy`.

// Sobe o processo (transporte stdio) e faz o handshake.
// `command` é o argv completo.
server_start :: proc(name: string, command: []string) -> (s: ^Server, ok: bool) {
    if len(command) == 0 do return nil, false

    // O leitor do stdio aloca e libera em outra thread. O `context.allocator`
    // do chamador pode ser um tracking allocator de teste, não thread-safe;
    // o estado do Server usa o heap, que é o alocador de produção.
    allocator := runtime.heap_allocator()
    s = new(Server, allocator)
    s.allocator = allocator
    s.name = strings.clone(name, allocator)
    s.command = make([]string, len(command), allocator)
    for c, i in command do s.command[i] = strings.clone(c, allocator)
    s.transport = .Stdio
    s.tools = make([dynamic]Remote_Tool, allocator)
    s.buffer = make([dynamic]byte, allocator)
    s.pending = make(map[i64]^Pending, allocator)
    s.next_id = 1

    // O processo já nasce apontando para `s`: a thread leitora recebe `s` e
    // nunca um endereço temporário (foi o que travou a primeira versão da
    // reconexão).
    if !stdio_spawn(s) {
        server_destroy(s)
        return nil, false
    }

    s.alive = true
    if !server_initialize(s) {
        // O handshake pode ter deixado thread leitora, pipes e processo vivos:
        // `server_destroy` é o dono único do ciclo de vida.
        server_destroy(s)
        return nil, false
    }
    return s, true
}
// Abre pipes, sobe o processo e a thread leitora para `s`. Não faz handshake:
// usado tanto pelo `server_start` quanto pela reconexão.
@(private)
stdio_spawn :: proc(s: ^Server) -> bool {
    in_r, in_w, p_err := os.pipe()
    if p_err != nil do return false

    out_r, out_w, p_err2 := os.pipe()
    if p_err2 != nil {
        os.close(in_r); os.close(in_w)
        return false
    }

    desc := os.Process_Desc {
        command = s.command,
        stdin   = in_r,
        stdout  = out_w,
        // stderr herda o terminal: mensagens do servidor aparecem para o
        // usuário e nunca corrompem o canal JSON-RPC.
        stderr  = nil,
    }

    proc_handle, start_err := os.process_start(desc)
    // O filho ficou com as suas cópias; o pai fecha as pontas que não usa.
    os.close(in_r)
    os.close(out_w)

    if start_err != nil {
        os.close(in_w)
        os.close(out_r)
        return false
    }

    s.process = proc_handle
    s.stdin = in_w
    s.stdout = out_r
    s.reader_stop = false
    s.dead = false

    // A thread leitora precisa existir antes de qualquer requisição: é ela que
    // entrega as respostas (e libera as threads que esperam).
    s.reader = thread.create(reader_loop)
    s.reader.data = s
    thread.start(s.reader)
    return true
}
@(private)
server_stop :: proc(s: ^Server) {
    if s == nil do return
    s.alive = false

    // Encerra a thread leitora (só existe no transporte stdio). Fechar o
    // stdout a acorda se ela estiver dormindo esperando dados.
    if s.reader != nil {
        s.reader_stop = true
        if s.stdout != nil {
            os.close(s.stdout)
            s.stdout = nil
        }
        thread.join(s.reader)
        thread.destroy(s.reader)
        s.reader = nil
    }

    if s.transport == .Streamable_HTTP {
        http_end_session(s)
        return
    }

    // Fechar o stdin sinaliza EOF: servidores bem comportados saem sozinhos.
    if s.stdin != nil {
        os.close(s.stdin)
        s.stdin = nil
    }
    if s.process.pid != 0 {
        _ = os.process_kill(s.process)
        _, _ = os.process_wait(s.process)
        s.process = {}
    }
}
server_destroy :: proc(s: ^Server) {
    if s == nil do return
    allocator := s.allocator
    server_stop(s)
    delete(s.name, allocator)
    delete(s.buffer)
    if len(s.url) > 0 do delete(s.url, allocator)
    oauth_tokens_destroy(&s.oauth_tokens, allocator)
    if len(s.session_id) > 0 do delete(s.session_id, allocator)
    if len(s.bearer) > 0 do delete(s.bearer, allocator)
    if len(s.oauth_client_id) > 0 do delete(s.oauth_client_id, allocator)
    if len(s.oauth_client_secret) > 0 do delete(s.oauth_client_secret, allocator)
    for t in s.tools {
        delete(t.name, allocator)
        delete(t.description, allocator)
        delete(t.schema_json, allocator)
    }
    for c in s.command do delete(c, allocator)
    delete(s.command, allocator)
    delete(s.tools)
    if len(s.last_error) > 0 do delete(s.last_error, allocator)
    if len(s.dead_reason) > 0 do delete(s.dead_reason, allocator)
    for _, pending in s.pending {
        if len(pending.line) > 0 do delete(pending.line, allocator)
    }
    delete(s.pending)
    free(s, allocator)
}
