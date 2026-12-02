package tests

// Prova de aceite do R1 que faltava na rodada anterior: "rodar um turno, matar
// o processo, subir de novo → o provider recebe o histórico anterior".
//
// A rodada 28 provou isso com provedor morto (a mensagem e o `assistant` de erro
// voltavam ao contexto). Aqui o provedor é real: `make_compatible_provider`
// apontado para um servidor HTTP na loopback, que devolve um corpo
// `choices[0].message` de verdade e **guarda o corpo recebido**. O que se compara
// é o payload que sai do processo, não o estado interno.
//
// O "restart" é: sessão em RAM #1 -> `session_save` -> descarta tudo ->
// `session_load` -> `Agent` #2 -> `agent_loop` com uma mensagem -> payload.
// Nada de `fork`: o que o restart põe à prova é a serialização, e ela é
// exatamente a mesma nos dois casos.

import "core:fmt"
import "core:encoding/json"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:testing"
import "core:time"

import agnt_core "../src/agnt_core"
import agnt_types "../src/agnt_types"
import agnt_ports "../src/agnt_ports"
import providers "../src/adapters/providers"

// --- servidor de provedor falso ---

Provider_Mock :: struct {
    listener: net.TCP_Socket,
    port:     int,
    // Último corpo (payload JSON) recebido. Buffer fixo, sem alocação: a
    // requisição de um turno é pequena, e assim o mock não tem dono de memória
    // para errar (a versão com `strings.clone` produzia `bad free` na limpeza).
    body_buf: [64 * 1024]byte,
    body_len: int,
    hits:      int,
    mu:        ^sync.Mutex,
    done:      bool,
}

// Resposta mínima que `parse_completion_body` aceita.
PROVIDER_REPLY :: `{"choices":[{"message":{"role":"assistant","content":"ok, recebi"}}]}`

provider_mock_start :: proc(t: ^testing.T, mu: ^sync.Mutex) -> (^Provider_Mock, ^thread.Thread) {
    ep, parsed := net.parse_endpoint("127.0.0.1:0")
    if !parsed {
        testing.expect(t, false, "endpoint inválido")
        return nil, nil
    }
    listener, listen_err := net.listen_tcp(ep)
    if listen_err != nil {
        testing.expectf(t, false, "listen falhou: %v", listen_err)
        return nil, nil
    }
    bound, _ := net.bound_endpoint(listener)

    m := new(Provider_Mock)
    m.listener = listener
    m.port = bound.port
    m.mu = mu

    th := thread.create_and_start_with_poly_data(m, provider_mock_loop)
    return m, th
}

provider_mock_loop :: proc(m: ^Provider_Mock) {
    for {
        if m.done do break
        sock, _, err := net.accept_tcp(m.listener)
        if err != nil do break
        provider_mock_handle(m, sock)
        net.close(sock)
    }
}

provider_mock_handle :: proc(m: ^Provider_Mock, sock: net.TCP_Socket) {
    raw := strings.builder_make()
    defer strings.builder_destroy(&raw)

    buf: [8192]byte
    header_end := -1
    body_len := 0
    for header_end < 0 {
        n, recv_err := net.recv(sock, buf[:])
        if n <= 0 || recv_err != nil do return
        strings.write_bytes(&raw, buf[:n])
        text := string(raw.buf[:strings.builder_len(raw)])
        if idx := strings.index(text, "\r\n\r\n"); idx >= 0 {
            header_end = idx
            head := text[:idx]
            if cl := strings.index(head, "Content-Length: "); cl >= 0 {
                digits := head[cl + len("Content-Length: "):]
                if nl := strings.index(digits, "\r\n"); nl >= 0 do digits = digits[:nl]
                for ch in digits {
                    if ch < '0' || ch > '9' do break
                    body_len = body_len * 10 + int(ch - '0')
                }
            }
            for strings.builder_len(raw) - (header_end + 4) < body_len {
                n2, err2 := net.recv(sock, buf[:])
                if n2 <= 0 || err2 != nil do break
                strings.write_bytes(&raw, buf[:n2])
            }
            break
        }
    }

    full := string(raw.buf[:strings.builder_len(raw)])
    if len(full) > header_end + 4 {
        body := full[header_end + 4:]
        n := min(len(body), len(m.body_buf))
        sync.mutex_lock(m.mu)
        m.hits += 1
        copy(m.body_buf[:n], body[:n])
        m.body_len = n
        sync.mutex_unlock(m.mu)
    }

    reply := fmt.tprintf(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
        len(PROVIDER_REPLY), PROVIDER_REPLY)
    sent := 0
    reply_bytes := transmute([]byte)reply
    for sent < len(reply_bytes) {
        n, _ := net.send(sock, reply_bytes[sent:])
        if n <= 0 do return
        sent += n
    }
}

provider_mock_stop :: proc(m: ^Provider_Mock, th: ^thread.Thread) {
    if m != nil {
        m.done = true
        // Fechar o listener não acorda um `accept` bloqueado no Linux.
        if wake, err := net.dial_tcp_from_hostname_and_port_string(fmt.tprintf("127.0.0.1:%d", m.port)); err == nil {
            net.close(wake)
        }
        net.close(m.listener)
    }
    if th != nil {
        thread.join(th)
        thread.destroy(th)
    }
    if m != nil do free(m)
}

// --- canal de memória: entrega uma mensagem e depois fecha ---

Memory_Channel :: struct {
    pending: [2]string,
    count:   int,
    next:    int,
    sent:    [4]string,
    sent_n:  int,
}

mem_channel_poll :: proc(self: rawptr) -> (agnt_types.Message, bool) {
    s := cast(^Memory_Channel)self
    if s.next >= s.count do return {}, false
    text := s.pending[s.next]
    s.next += 1
    return agnt_types.Message {
        role = .User,
        content = strings.clone(text),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }, true
}

mem_channel_send :: proc(self: rawptr, msg: agnt_types.Message) -> bool {
    s := cast(^Memory_Channel)self
    if s.sent_n < len(s.sent) {
        s.sent[s.sent_n] = strings.clone(msg.content)
        s.sent_n += 1
    }
    return true
}

// Entregues as mensagens roteirizadas, o canal se declara fechado — sem isso o
// `agent_loop` fica dormindo esperando mensagem que nunca vem.
mem_channel_is_closed :: proc(self: rawptr) -> bool {
    s := cast(^Memory_Channel)self
    return s.next >= s.count
}

make_memory_channel :: proc(pending: []string) -> agnt_ports.Channel {
    s := new(Memory_Channel)
    for p, i in pending {
        if i >= len(s.pending) do break
        s.pending[i] = p
    }
    s.count = min(len(pending), len(s.pending))
    return agnt_ports.Channel {
        data = s,
        send = mem_channel_send,
        poll = mem_channel_poll,
        is_closed = mem_channel_is_closed,
    }
}

// Quantas mensagens do histórico o payload enviado ao provedor carrega.
count_payload_messages :: proc(t: ^testing.T, body: string) -> int {
    root, err := json.parse(transmute([]byte)body, json.DEFAULT_SPECIFICATION, true)
    if err != nil {
        testing.expectf(t, false, "payload não é JSON: %v", err)
        return -1
    }
    defer json.destroy_value(root)

    obj, is_obj := root.(json.Object)
    if !is_obj do return -1
    value, has := obj["messages"]
    if !has do return -1
    arr, is_arr := value.(json.Array)
    if !is_arr do return -1
    return len(arr)
}

// --- o teste ---

@(test)
test_session_survives_restart_and_provider_sees_history :: proc(t: ^testing.T) {
    mu := new(sync.Mutex)
    defer free(mu)

    mock, th := provider_mock_start(t, mu)
    if mock == nil do return
    defer provider_mock_stop(mock, th)

    root := make_temp_root(t, "restart")
    defer { os.remove_all(root); delete(root) }

    workspace := strings.concatenate({root, "/ws"}, context.allocator)
    defer delete(workspace)
    _ = os.make_directory(workspace)

    api_base := fmt.aprintf("http://127.0.0.1:%d/v1/chat/completions", mock.port)
    defer delete(api_base)
    memory := agnt_core.memory_init(workspace)

    // --- processo #1: um turno normal ---
    {
        session := new(agnt_types.Session)
        // Clonado, não literal: `session_destroy` libera o id, e liberar um
        // literal é `bad free` (o app real vem de `session_load`, que clona).
        session.id = strings.clone("default-cli-session")
        session.messages = make([dynamic]agnt_types.Message)
        session.metadata = make(map[string]string)

        ch := make_memory_channel([]string{"primeira pergunta"})
        agent := agnt_core.Agent {
            session       = session,
            channel       = ch,
            provider      = providers.make_compatible_provider(api_base, "k", "m"),
            memory        = memory,
            turn_deadline = 30 * time.Second,
            state_root    = root,
        }
        agnt_core.agent_loop(&agent)
        free(agent.provider.data)

        testing.expect(t, agent.channel.data != nil)
        mem_ch := cast(^Memory_Channel)ch.data
        testing.expectf(t, mem_ch.sent_n >= 1, "o canal devia ter recebido a resposta")
        for i in 0 ..< mem_ch.sent_n do delete(mem_ch.sent[i])
        free(mem_ch)

        // Processo #1 termina: a sessão em RAM é descartada.
        agnt_core.session_destroy(session)
        free(session)
    }

    // O arquivo tem que existir: é o único elo entre os dois processos.
    testing.expect(t, os.exists(agnt_core.session_store_path(root, context.temp_allocator)),
        "session.json deveria ter sido gravado no fim do turno")

    // --- processo #2: retoma e faz outro turno ---
    loaded, loaded_ok := agnt_core.session_load(root)
    testing.expect(t, loaded_ok, "session_load deveria achar o arquivo do turno anterior")
    testing.expect(t, len(loaded.messages) >= 2, "ida e volta no turno anterior: user + assistant")

    {
        ch := make_memory_channel([]string{"segunda pergunta"})
        provider := providers.make_compatible_provider(api_base, "k", "m")
        agent := agnt_core.Agent {
            session       = &loaded,
            channel       = ch,
            provider      = provider,
            memory        = memory,
            turn_deadline = 30 * time.Second,
            state_root    = root,
        }
        agnt_core.agent_loop(&agent)
        free(agent.provider.data)

        mem_ch := cast(^Memory_Channel)ch.data
        for i in 0 ..< mem_ch.sent_n do delete(mem_ch.sent[i])
        free(mem_ch)
    }

    // O que o provedor recebeu no turno do processo #2 tem que conter a conversa
    // anterior: sem persistência, este número seria 2 (system + pergunta nova).
    sync.mutex_lock(mu)
    body := string(mock.body_buf[:mock.body_len])
    hits := mock.hits
    sync.mutex_unlock(mu)

    testing.expect(t, hits >= 2, "o provedor deveria ter sido chamado nos dois processos")

    total := count_payload_messages(t, body)
    // 1 system (diretriz de memória) + 2 do histórico retomado + 1 pergunta nova.
    testing.expectf(t, total >= 4, "payload deveria trazer o histórico retomado; veio %d mensagem(ns)", total)
    testing.expect(t, strings.contains(body, "primeira pergunta"),
        "o texto do turno anterior tem que estar no payload enviado ao provedor")

    agnt_core.session_destroy(&loaded)
    delete(memory.workspace_path)
    delete(memory.entries)
    free(memory)
}
