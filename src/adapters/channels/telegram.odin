package channels

import "../../agnt_types"
import "../../agnt_ports"
import "core:fmt"
import "core:os"
import "core:encoding/json"
import "core:strings"
import "core:time"
import "core:strconv"

Telegram_Channel :: struct {
    token:     string,
    offset:    int,
    chat_id:   i64,
    api_base:  string,
}

Update_Response :: struct {
    ok:     bool,
    result: []struct {
        update_id: int,
        message: struct {
            message_id: int,
            from: struct {
                id: i64,
            },
            chat: struct {
                id: i64,
            },
            text: string,
        },
    },
}

// Auxiliar para escapar strings JSON mantendo UTF-8 (emojis/acentos) brutos
json_escape_utf8 :: proc(s: string, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    for r in s {
        switch r {
        case '"':  strings.write_string(&b, "\\\"")
        case '\\': strings.write_string(&b, "\\\\")
        case '\b': strings.write_string(&b, "\\b")
        case '\f': strings.write_string(&b, "\\f")
        case '\n': strings.write_string(&b, "\\n")
        case '\r': strings.write_string(&b, "\\r")
        case '\t': strings.write_string(&b, "\\t")
        case:      strings.write_rune(&b, r)
        }
    }
    return strings.to_string(b)
}

telegram_send :: proc(self: rawptr, msg: agnt_types.Message) -> bool {
    s := cast(^Telegram_Channel)self
    if s.chat_id == 0 {
        fmt.println("[Telegram Error] No chat_id established yet.")
        return false
    }

    url := strings.concatenate({s.api_base, s.token, "/sendMessage"})
    defer delete(url)

    // Escapa o conteúdo mantendo UTF-8
    escaped_text := json_escape_utf8(msg.content)
    defer delete(escaped_text)

    // Monta o JSON manualmente para garantir UTF-8 e evitar escape de unicode indesejado
    // Adicionado parse_mode: Markdown para suportar formatação
    payload := fmt.aprintf(`{{"chat_id": %d, "text": "%s", "parse_mode": "Markdown"}}`, s.chat_id, escaped_text)
    defer delete(payload)
    
    fmt.printf("[Debug Telegram] Payload (UTF-8): %s\n", payload)

    fmt.printf("[Telegram] Enviando resposta para chat %d...\n", s.chat_id)

    desc := os.Process_Desc {
        command = []string {
            "curl", "-s", "-X", "POST", url,
            "-H", "Content-Type: application/json",
            "--data-binary", payload,
        },
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil {
        fmt.println("[Telegram Error] Failed to execute curl for sendMessage:", err)
        return false
    }
    defer delete(stdout)
    defer delete(stderr)

    if state.exit_code != 0 {
        fmt.printf("[Telegram Error] Curl sendMessage failed with code: %d\n", state.exit_code)
        if len(stderr) > 0 {
            fmt.printf("Stderr: %s\n", string(stderr))
        }
        return false
    }

    // Log "bonito" da resposta
    SendMessage_Response :: struct {
        ok:          bool,
        description: string,
        result: struct {
            message_id: int,
            text:       string,
        },
    }

    resp_data: SendMessage_Response
    if json.unmarshal(stdout, &resp_data) == nil {
        if resp_data.ok {
            fmt.printf("[Telegram API] Mensagem #%d enviada com sucesso: %s\n", 
                       resp_data.result.message_id, resp_data.result.text)
        } else {
            fmt.printf("[Telegram API Error] %s\n", resp_data.description)
        }
    }

    return true
}

telegram_poll :: proc(self: rawptr) -> (agnt_types.Message, bool) {
    s := cast(^Telegram_Channel)self

    url := strings.concatenate({s.api_base, s.token, "/getUpdates"})
    defer delete(url)

    offset_str := fmt.tprintf("%d", s.offset)
    
    desc := os.Process_Desc {
        command = []string {
            "curl", "-s", "-X", "GET", 
            // timeout=30 no Telegram diz para ele segurar a conexão se não houver msg
            // --max-time 35 no curl garante que o curl espere um pouco mais que o servidor
            fmt.tprintf("%s?offset=%d&timeout=30", url, s.offset),
            "--max-time", "35",
        },
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil {
        fmt.println("[Telegram Error] Failed to execute curl for getUpdates:", err)
        return {}, false
    }
    defer delete(stdout)
    defer delete(stderr)

    if state.exit_code != 0 {
        fmt.printf("[Telegram Error] Curl getUpdates failed with code: %d\n", state.exit_code)
        if len(stderr) > 0 {
            fmt.printf("Stderr: %s\n", string(stderr))
        }
        return {}, false
    }

    if len(stdout) == 0 {
        return {}, false
    }

    resp_data: Update_Response
    unmarshal_err := json.unmarshal(stdout, &resp_data)
    if unmarshal_err != nil {
        fmt.println("[Telegram Error] Failed to parse JSON from getUpdates:", unmarshal_err)
        // fmt.printf("Raw Output: %s\n", string(stdout)) // Descomente para debug pesado
        return {}, false
    }

    if !resp_data.ok {
        fmt.println("[Telegram Error] API returned ok=false")
        return {}, false
    }

    if len(resp_data.result) == 0 {
        return {}, false
    }

    // Process the first available update
    update := resp_data.result[0]
    s.offset = update.update_id + 1
    s.chat_id = update.message.chat.id

    if len(update.message.text) == 0 {
        return {}, false
    }

    fmt.printf("[Telegram] Mensagem recebida de chat %d: %s\n", s.chat_id, update.message.text)

    msg := agnt_types.Message {
        role = .User,
        content = strings.clone(update.message.text),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }

    return msg, true
}

make_telegram_channel :: proc(token: string) -> agnt_ports.Channel {
    data := new(Telegram_Channel)
    data.token = token
    data.api_base = "https://api.telegram.org/bot"
    data.offset = 0
    data.chat_id = 0
    
    return agnt_ports.Channel {
        data = data,
        send = telegram_send,
        poll = telegram_poll,
    }
}
