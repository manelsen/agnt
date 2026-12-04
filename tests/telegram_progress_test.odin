package tests

import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

import agnt_ports "../src/agnt_ports"
import channels "../src/adapters/channels"

// Servidor mínimo para inspecionar o corpo de sendMessage/editMessageText.
// Não é um Bot API: só prova que o progresso faz uma mensagem e depois edita.
Progress_Mock :: struct {
    listener: net.TCP_Socket,
    port:     int,
    count:    int,
    body_buf: [2][8192]u8,
    body_len: [2]int,
    lock:     sync.Mutex,
}

progress_mock_read_request :: proc(sock: net.TCP_Socket) -> string {
    buf: [16384]byte
    total := 0
    for total < len(buf) {
        n, err := net.recv(sock, buf[total:])
        if n <= 0 || err != nil do break
        total += n
        text := string(buf[:total])
        sep := strings.index(text, "\r\n\r\n")
        if sep >= 0 {
            head := text[:sep]
            body_len := 0
            if cl := strings.index(head, "Content-Length: "); cl >= 0 {
                digits := head[cl + len("Content-Length: "):]
                if nl := strings.index(digits, "\r\n"); nl >= 0 do digits = digits[:nl]
                if n, ok := strconv.parse_int(digits); ok do body_len = n
            }
            if total >= sep + 4 + body_len do break
        }
    }
    return strings.clone(string(buf[:total]))
}

progress_mock_loop :: proc(m: ^Progress_Mock) {
    for i in 0 ..< m.count {
        sock, _, err := net.accept_tcp(m.listener)
        if err != nil do return

        request := progress_mock_read_request(sock)
        defer delete(request)
        if sep := strings.index(request, "\r\n\r\n"); sep >= 0 {
            body := request[sep + 4:]
            n := min(len(body), len(m.body_buf[i]))
            sync.mutex_lock(&m.lock)
            copy(m.body_buf[i][:n], body[:n])
            m.body_len[i] = n
            sync.mutex_unlock(&m.lock)
        }

        body := `{"ok":true,"result":{"message_id":7,"text":""}}`
        reply := fmt.tprintf(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
            len(body), body)
        bytes := transmute([]byte)reply
        sent := 0
        for sent < len(bytes) {
            n, err := net.send(sock, bytes[sent:])
            if n <= 0 || err != nil do break
            sent += n
        }
        net.close(sock)
    }
}

progress_mock_start :: proc(t: ^testing.T) -> (^Progress_Mock, ^thread.Thread) {
    ep, ok := net.parse_endpoint("127.0.0.1:0")
    if !ok {
        testing.expect(t, false, "endpoint inválido")
        return nil, nil
    }
    listener, err := net.listen_tcp(ep)
    if err != nil {
        testing.expectf(t, false, "listen falhou: %v", err)
        return nil, nil
    }
    bound, _ := net.bound_endpoint(listener)

    m := new(Progress_Mock)
    m.listener = listener
    m.port = bound.port
    m.count = 2
    return m, thread.create_and_start_with_poly_data(m, progress_mock_loop)
}

progress_mock_stop :: proc(m: ^Progress_Mock, th: ^thread.Thread) {
    if th != nil {
        thread.join(th)
        thread.destroy(th)
    }
    if m != nil {
        net.close(m.listener)
        free(m)
    }
}

@(test)
test_telegram_progress_window_and_redaction :: proc(t: ^testing.T) {
    mock, th := progress_mock_start(t)
    if mock == nil do return
    defer progress_mock_stop(mock, th)

    api := fmt.aprintf("http://127.0.0.1:%d/bot", mock.port)
    defer delete(api)
    // O canal deriva o offset de HOME; não toca no estado real.
    old_home, had_home := os.lookup_env("HOME", context.allocator)
    root := make_temp_root(t, "telegram-progress")
    defer { os.remove_all(root); delete(root) }
    os.set_env("HOME", root)
    ch := channels.make_telegram_channel("TOKEN", api)
    if had_home {
        os.set_env("HOME", old_home)
        delete(old_home)
    } else {
        os.unset_env("HOME")
    }
    tg := cast(^channels.Telegram_Channel)ch.data
    tg.chat_id = 99

    lines: [12]agnt_ports.Tool_Progress_Line
    for i in 0 ..< len(lines) {
        lines[i] = {
            tool    = fmt.aprintf("tool%02d", i),
            success = true,
            summary = "ok · 10 B",
        }
    }
    defer {
        for line in lines do delete(line.tool)
    }

    ok := ch.progress(ch.data, agnt_ports.Tool_Progress {
        round = 1,
        max_rounds = 30,
        total = len(lines),
        lines = lines[:],
    })
    testing.expect(t, ok)

    body0 := string(mock.body_buf[0][:mock.body_len[0]])
    testing.expect(t, !strings.contains(body0, `"message_id"`))
    testing.expect(t, strings.contains(body0, "tool02"))
    testing.expect(t, strings.contains(body0, "tool11"))
    testing.expect(t, !strings.contains(body0, "tool00"))
    testing.expect(t, !strings.contains(body0, "tool01"))

    done := ch.progress(ch.data, agnt_ports.Tool_Progress {
        round = 2,
        max_rounds = 30,
        total = len(lines),
        lines = lines[:],
        done = true,
    })
    testing.expect(t, done)
    body1 := string(mock.body_buf[1][:mock.body_len[1]])
    testing.expect(t, strings.contains(body1, `"message_id": 7`))
    testing.expect(t, strings.contains(body1, "turno concluído"))

    delete(tg.state_path)
    delete(tg.workspace_path)
    free(ch.data)
}
