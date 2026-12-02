package agnt_core

import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Webhook que acorda o agente.
//
// Um cliente HTTP faz `POST /hook` com o texto da tarefa e o agente trata como
// se o usuário tivesse digitado. Isso é o que permite "acorde quando o CI
// quebrar" sem um segundo laço de agente.
//
// Decisões (docs/RFC-005-agente-como-processo.md §2.6):
//
//  * `AGNT_HOOK_TOKEN` é OBRIGATÓRIO. Um endpoint sem autenticação numa VM é um
//    shell remoto disfarçado: corpo → mensagem → tool call → `run_shell_command`;
//  * só em 127.0.0.1. Expor na internet exige TLS e rate limit, que não cabem
//    aqui; quem precisa usa túnel SSH;
//  * comparação de token em tempo constante (não vaza prefixo por timing);
//  * responde `202` e enfileira — não bloqueia o cliente por 10 min de turno.
HTTP_HOOK_PORT_DEFAULT :: 33419

// Mensagens recebidas e ainda não consumidas pelo laço.
MAX_INBOX :: 16

Webhook_State :: struct {
    listen_socket: net.TCP_Socket,
    listening:     bool,
    token:         string,
    inbox:         [MAX_INBOX]string,
    count:         int,
    lock:          sync.Mutex,
    stop:          bool,
}

webhook_state: Webhook_State

// Compara em tempo constante: sempre percorre o token inteiro, independente de
// onde divergiu. `len(a) != len(b)` continua vazando o tamanho, que é aceitável
// (o token tem tamanho fixo conhecido).
token_equals :: proc(a: string, b: string) -> bool {
    if len(a) != len(b) do return false
    diff: u8 = 0
    for i in 0 ..< len(a) {
        diff |= a[i] ~ b[i]
    }
    return diff == 0
}

// Extrai o bearer do header `Authorization` ou do header `X-Agnt-Token`.
// Aceita os dois porque `Authorization` é o padrão, mas `X-Agnt-Token` é mais
// fácil de usar em CI.
extract_hook_token :: proc(headers: string) -> string {
    if value := header_value(headers, "x-agnt-token"); len(value) > 0 {
        return value
    }
    value := header_value(headers, "authorization")
    if len(value) == 0 do return ""
    // Esquema é case-insensitive (RFC 7235): `bearer`, `Bearer` e `BEARER` valem.
    if len(value) > 7 && token_equals(strings.to_lower(value[:7], context.temp_allocator), "bearer ") {
        return strings.trim_space(value[7:])
    }
    return value
}

// Valor de um header, sem depender de estar no fim da lista.
header_value :: proc(headers: string, name_lower: string) -> string {
    lowered := strings.to_lower(headers, context.temp_allocator)
    // `\r\n` na frente: casar `x-agnt-token:` no meio de outro header não pode.
    needle := strings.concatenate({"\r\n", name_lower, ":"}, context.temp_allocator)
    if idx := strings.index(lowered, needle); idx >= 0 {
        rest := headers[idx + len(needle):]
        end := strings.index(rest, "\r\n")
        if end < 0 do end = len(rest)
        return strings.trim_space(rest[:end])
    }
    return ""
}

// Separa cabeçalho de corpo (o Content-Length diz onde um termina).
split_http_request :: proc(raw: string) -> (headers: string, body: string, ok: bool) {
    idx := strings.index(raw, "\r\n\r\n")
    if idx < 0 do return "", "", false
    headers = raw[:idx]
    body = raw[idx + 4:]
    return headers, body, true
}

// Enfileira uma mensagem. Devolve `false` quando a caixa está cheia — descartar
// é melhor que crescer sem limite num processo que roda por semanas.
webhook_enqueue :: proc(text: string) -> bool {
    sync.mutex_lock(&webhook_state.lock)
    defer sync.mutex_unlock(&webhook_state.lock)

    if webhook_state.count >= MAX_INBOX do return false
    webhook_state.inbox[webhook_state.count] = strings.clone(text)
    webhook_state.count += 1
    return true
}

// Esvazia a caixa (usado na parada e nos testes).
webhook_clear :: proc() {
    sync.mutex_lock(&webhook_state.lock)
    defer sync.mutex_unlock(&webhook_state.lock)
    for i in 0 ..< webhook_state.count {
        delete(webhook_state.inbox[i])
        webhook_state.inbox[i] = ""
    }
    webhook_state.count = 0
}

// Retira a próxima mensagem (ou "" quando não há).
webhook_dequeue :: proc() -> (text: string, ok: bool) {
    sync.mutex_lock(&webhook_state.lock)
    defer sync.mutex_unlock(&webhook_state.lock)

    if webhook_state.count == 0 do return "", false
    text = webhook_state.inbox[0]
    for i in 0 ..< webhook_state.count - 1 {
        webhook_state.inbox[i] = webhook_state.inbox[i + 1]
    }
    webhook_state.count -= 1
    webhook_state.inbox[webhook_state.count] = ""
    return text, true
}

send_http_reply :: proc(client: net.TCP_Socket, status: string, body: string, extra: string) {
    reply := strings.concatenate({
        "HTTP/1.1 ", status, "\r\n",
        "Content-Type: application/json; charset=utf-8\r\n",
        "Content-Length: ", fmt.tprintf("%d", len(body)), "\r\n",
        extra,
        "Connection: close\r\n\r\n",
        body,
    }, context.temp_allocator)
    raw := transmute([]byte)reply
    sent := 0
    for sent < len(raw) {
        n, err := net.send_tcp(client, raw[sent:])
        if err != nil || n <= 0 do return
        sent += n
    }
}

webhook_handle_connection :: proc(client: net.TCP_Socket) {
    defer net.close(client)
    defer free_all(context.temp_allocator)

    buffer := make([]byte, 64 * 1024, context.temp_allocator)
    // Leitura única com timeout curto: o corpo é uma mensagem de texto, não um
    // upload. Requisição maior que o buffer é truncada e o JSON do cliente que
    // reclame — comportamento aceitável e documentado.
    _ = net.set_option(client, .Receive_Timeout, 2 * time.Second)
    n, recv_err := net.recv_tcp(client, buffer)
    if recv_err != nil || n <= 0 do return

    raw := string(buffer[:n])
    headers, body, split_ok := split_http_request(raw)
    if !split_ok {
        send_http_reply(client, "400 Bad Request", `{"error":"malformed"}`, "")
        return
    }

    if !strings.has_prefix(headers, "POST /hook") {
        send_http_reply(client, "404 Not Found", `{"error":"not found"}`, "")
        return
    }

    received := extract_hook_token(headers)
    if !token_equals(received, webhook_state.token) {
        // 401 sem detalhe: não confirma nada sobre a configuração.
        send_http_reply(client, "401 Unauthorized", `{"error":"unauthorized"}`, "")
        return
    }

    text := strings.trim_space(body)
    if len(text) == 0 {
        send_http_reply(client, "400 Bad Request", `{"error":"empty body"}`, "")
        return
    }

    if !webhook_enqueue(text) {
        send_http_reply(client, "429 Too Many Requests", `{"error":"inbox full"}`, "")
        return
    }

    fmt.printf("[Webhook] mensagem enfileirada (%d bytes)\n", len(text))
    send_http_reply(client, "202 Accepted", `{"status":"queued"}`, "")
}

webhook_accept_loop :: proc(t: ^thread.Thread) {
    for !webhook_state.stop {
        client, _, accept_err := net.accept_tcp(webhook_state.listen_socket)
        if accept_err != nil {
            // Timeout do accept é o caminho normal: reavalia `stop`.
            continue
        }
        webhook_handle_connection(client)
    }
}

// Sobe o servidor. Sem token, NÃO sobe — e diz por quê.
webhook_start :: proc(port: int, token: string) -> bool {
    if len(token) == 0 {
        fmt.println("[Webhook] AGNT_HOOK_TOKEN não definido; servidor de gatilho desligado.")
        fmt.println("          Sem token, um endpoint local vira shell remoto: corpo → tool call → shell.")
        return false
    }

    socket, listen_err := net.listen_tcp(net.Endpoint{ address = net.IP4_Address{127, 0, 0, 1}, port = port })
    if listen_err != nil {
        fmt.printf("[Webhook] não consegui abrir 127.0.0.1:%d (%v); seguindo sem gatilho.\n", port, listen_err)
        return false
    }
    // Sem isso o `accept` bloquearia para sempre e o shutdown não pararia a
    // thread.
    _ = net.set_option(socket, .Receive_Timeout, 1 * time.Second)

    webhook_state = Webhook_State {
        listen_socket = socket,
        listening     = true,
        token         = strings.clone(token),
    }

    t := start_inherited_thread(webhook_accept_loop)
    if t == nil {
        fmt.println("[Webhook] não consegui criar a thread de aceitação.")
        return false
    }

    fmt.printf("[Webhook] ouvindo em http://127.0.0.1:%d/hook (POST, token obrigatório)\n", port)
    return true
}

// Fecha o socket e marca parada; a thread de aceitação sai no próximo timeout.
webhook_stop :: proc() {
    webhook_stop_inner()
}

webhook_stop_inner :: proc() {
    webhook_state.stop = true
    if webhook_state.listening {
        net.close(webhook_state.listen_socket)
        webhook_state.listening = false
    }
}
