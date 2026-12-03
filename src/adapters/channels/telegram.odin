package channels

import "../../agnt_types"
import "../../agnt_ports"
import "../../agnt_util"
import "core:fmt"
import "core:os"
import "core:encoding/json"
import "core:strings"
import "core:time"
import "core:strconv"
import "core:path/filepath"

Telegram_Channel :: struct {
    token:     string,
    offset:    int,
    chat_id:   i64,
    api_base:  string,
    state_path: string, // offset persistido entre execuções

    // Backoff de rede: a API do Telegram cai e volta, e sem isto o agente
    // martelava `getUpdates` em loop fechado enquanto o erro durasse.
    failures:          int,
    next_attempt_at:   time.Time,
}

// Espera mínima entre tentativas depois de uma falha: 1 s, 2 s, 4 s... até 30 s.
TELEGRAM_BACKOFF_MAX :: 30 * time.Second

// Persiste o offset já processado, evitando reprocessar mensagens antigas no boot.
telegram_save_offset :: proc(s: ^Telegram_Channel) {
    if len(s.state_path) == 0 do return
    _ = os.write_entire_file(s.state_path, transmute([]byte)fmt.tprintf("%d", s.offset))
}

telegram_load_offset :: proc(s: ^Telegram_Channel) {
    if len(s.state_path) == 0 do return
    data, err := os.read_entire_file(s.state_path, context.allocator)
    if err != nil do return
    defer delete(data)
    if v, ok := strconv.parse_int(strings.trim_space(string(data))); ok {
        s.offset = v
    }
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

// `json.unmarshal` aloca `result` e o texto de cada update. O valor zero é
// seguro, então este destroy também serve para o caminho de erro parcial.
telegram_update_destroy :: proc(r: ^Update_Response) {
    for &update in r.result {
        if len(update.message.text) > 0 do delete(update.message.text)
    }
    delete(r.result)
    r^ = {}
}

SendMessage_Response :: struct {
    ok:          bool,
    description: string,
    result: struct {
        message_id: int,
        text:       string,
    },
}

telegram_send_message_destroy :: proc(r: ^SendMessage_Response) {
    if len(r.description) > 0 do delete(r.description)
    if len(r.result.text) > 0 do delete(r.result.text)
    r^ = {}
}

// Auxiliar para escapar strings JSON mantendo UTF-8 (emojis/acentos) brutos

@(private)
telegram_post_payload :: proc(s: ^Telegram_Channel, url: string, payload: string) -> (ok: bool, status: int) {
    // O corpo vai em memória. Antes era arquivo temporário porque `curl` só
    // lia corpo de arquivo — e passar o JSON por argv estourava o E2BIG em
    // mensagens longas.
    resp, http_err := agnt_util.http_do({
        method  = "POST",
        url     = url,
        body    = payload,
        timeout = 30 * time.Second,
        headers = []agnt_util.Header{{"Content-Type", "application/json"}},
    })
    defer agnt_util.http_response_destroy(&resp)

    if http_err != .None {
        fmt.printf("[Telegram Error] Falha de rede no sendMessage: %v\n", http_err)
        return false, 0
    }

    status = resp.status
    if resp.status >= 400 {
        fmt.printf("[Telegram Error] sendMessage falhou com HTTP %d\n", resp.status)
        if len(resp.body) > 0 {
            fmt.printf("Corpo: %s\n", string(resp.body))
        }
        return false, status
    }

    resp_data: SendMessage_Response
    unmarshal_err := json.unmarshal(resp.body, &resp_data)
    defer telegram_send_message_destroy(&resp_data)
    if unmarshal_err == nil {
        if resp_data.ok {
            fmt.printf("[Telegram API] Mensagem #%d enviada com sucesso.\n", resp_data.result.message_id)
            return true, status
        }
        fmt.printf("[Telegram API Error] %s\n", resp_data.description)
        return false, status
    }
    return false, status
}

// Envia um pedaço. `html` é o resultado de `Markdown_To_Telegram_HTML`;
// `raw` é o Markdown original e serve de fallback literal se o Telegram
// recusar as entidades HTML com 400.
telegram_post :: proc(s: ^Telegram_Channel, url, raw, html: string) -> bool {
    escaped_html := agnt_util.json_escape(html)
    defer delete(escaped_html)
    payload := fmt.aprintf(`{{"chat_id": %d, "text": "%s", "parse_mode": "HTML"}}`, s.chat_id, escaped_html)
    defer delete(payload)

    ok, status := telegram_post_payload(s, url, payload)
    if ok do return true
    if status != 400 do return false

    // Fallback estrito: se o parser HTML recusar, manda o texto cru sem
    // parse_mode. Perder formatação é melhor que perder a resposta.
    fmt.println("[Telegram] HTML recusado; reenviando como texto puro.")
    escaped_raw := agnt_util.json_escape(raw)
    defer delete(escaped_raw)
    plain := fmt.aprintf(`{{"chat_id": %d, "text": "%s"}}`, s.chat_id, escaped_raw)
    defer delete(plain)
    plain_ok, _ := telegram_post_payload(s, url, plain)
    return plain_ok
}

@(private)
telegram_post_rich :: proc(s: ^Telegram_Channel, url, html: string) -> bool {
    escaped_html := agnt_util.json_escape(html)
    defer delete(escaped_html)
    payload := fmt.aprintf(`{{"chat_id": %d, "rich_message": {{"html": "%s"}}}}`, s.chat_id, escaped_html)
    defer delete(payload)
    ok, _ := telegram_post_payload(s, url, payload)
    return ok
}

@(private)
telegram_send_chunk :: proc(s: ^Telegram_Channel, url, raw: string) -> bool {
    if markdown_has_table(raw) {
        rich_url := strings.concatenate({s.api_base, s.token, "/sendRichMessage"})
        defer delete(rich_url)
        rich := Markdown_To_Telegram_Rich_HTML(raw)
        defer delete(rich)
        if telegram_post_rich(s, rich_url, rich) do return true
        // Se o servidor não suportar rich message, o HTML normal achata a
        // tabela e ainda entrega o conteúdo.
    }

    html := Markdown_To_Telegram_HTML(raw)
    defer delete(html)
    return telegram_post(s, url, raw, html)
}

telegram_send :: proc(self: rawptr, msg: agnt_types.Message) -> bool {
    s := cast(^Telegram_Channel)self
    if s.chat_id == 0 {
        fmt.println("[Telegram Error] No chat_id established yet.")
        return false
    }

    url := strings.concatenate({s.api_base, s.token, "/sendMessage"})
    defer delete(url)

    fmt.printf("[Telegram] Enviando resposta para chat %d...\n", s.chat_id)

    // O Telegram rejeita mensagens acima de 4096 caracteres: divide em pedaços,
    // preferindo quebrar em fim de linha.
    limit := 3800
    content := msg.content
    ok := true
    first := true
    for len(content) > limit {
        cut := limit
        for i := limit; i > limit / 2; i -= 1 {
            if content[i - 1] == '\n' {
                cut = i
                break
            }
        }
        if cut < len(content) {
            // Não corte uma sequência UTF-8 no meio; o Telegram recusa o
            // texto e o fallback perderia a mensagem inteira.
            for cut > 0 && (content[cut] & 0xC0) == 0x80 do cut -= 1
            if cut == 0 do cut = limit
        }
        if !telegram_send_chunk(s, url, content[:cut]) do ok = false
        content = content[cut:]
        first = false
    }
    if len(content) > 0 || first {
        if !telegram_send_chunk(s, url, content) do ok = false
    }
    return ok
}

telegram_poll :: proc(self: rawptr) -> (agnt_types.Message, bool) {
    s := cast(^Telegram_Channel)self

    // Ainda em espera por causa de uma falha recente?
    // `time.diff(início, fim)` devolve fim-início: para esperar, o deadline
    // precisa estar no futuro, então a ordem é `agora, deadline`.
    if s.failures > 0 && time.diff(time.now(), s.next_attempt_at) > 0 {
        return {}, false
    }

    msg, ok := telegram_poll_once(s)
    if ok || len(msg.content) > 0 {
        telegram_reset_backoff(s)
        return msg, ok
    }

    // Falha (ou nenhuma atualização): só conta como falha quando o poll deu
    // errado. `poll` normal vazio não deve gerar espera artificial.
    return msg, ok
}

telegram_reset_backoff :: proc(s: ^Telegram_Channel) {
    s.failures = 0
    s.next_attempt_at = {}
}

// Registra uma falha e calcula quando tentar de novo.
telegram_note_failure :: proc(s: ^Telegram_Channel) {
    s.failures += 1
    delay := time.Second
    for _ in 1..<s.failures {
        delay *= 2
        if delay >= TELEGRAM_BACKOFF_MAX do break
    }
    if delay > TELEGRAM_BACKOFF_MAX do delay = TELEGRAM_BACKOFF_MAX

    s.next_attempt_at = time.now()
    s.next_attempt_at = time.time_add(s.next_attempt_at, delay)
    fmt.printf("[Telegram] falha %d; nova tentativa em %v\n", s.failures, delay)
}

telegram_poll_once :: proc(s: ^Telegram_Channel) -> (agnt_types.Message, bool) {

    url := strings.concatenate({s.api_base, s.token, "/getUpdates", fmt.tprintf("?offset=%d&timeout=30", s.offset)})
    defer delete(url)

    // Long polling: o Telegram segura a conexão por até 30s quando não há
    // mensagem, então o timeout do cliente precisa ser maior que isso.
    resp, http_err := agnt_util.http_do({
        method  = "GET",
        url     = url,
        timeout = 35 * time.Second,
    })
    defer agnt_util.http_response_destroy(&resp)

    if http_err != .None {
        fmt.printf("[Telegram Error] Falha de rede no getUpdates: %v\n", http_err)
        telegram_note_failure(s)
        return {}, false
    }

    if resp.status >= 400 {
        fmt.printf("[Telegram Error] getUpdates falhou com HTTP %d\n", resp.status)
        telegram_note_failure(s)
        return {}, false
    }

    if len(resp.body) == 0 {
        // Resposta HTTP válida sem updates: o backoff cumpriu seu papel.
        telegram_reset_backoff(s)
        return {}, false
    }

    resp_data: Update_Response
    unmarshal_err := json.unmarshal(resp.body, &resp_data)
    // Registrado antes de qualquer retorno: um unmarshal que falha no meio já
    // deixou `result` e textos alocados.
    defer telegram_update_destroy(&resp_data)
    if unmarshal_err != nil {
        fmt.println("[Telegram Error] Failed to parse JSON from getUpdates:", unmarshal_err)
        // fmt.printf("Raw Output: %s\n", string(stdout)) // Descomente para debug pesado
        return {}, false
    }

    if !resp_data.ok {
        fmt.printf("[Telegram Error] API returned ok=false (resposta: %s)\n", string(resp.body)[:min(len(resp.body),300)])
        // 409 = outro processo consumindo o mesmo bot; 401 = token inválido.
        // Nos dois casos insistir rápido não ajuda.
        telegram_note_failure(s)
        return {}, false
    }

    if len(resp_data.result) == 0 {
        telegram_reset_backoff(s)
        return {}, false
    }

    // Processa a primeira atualização disponível.
    update := resp_data.result[0]
    s.chat_id = update.message.chat.id

    // O offset só é avançado DEPOIS de a mensagem virar `Message` válida.
    // Antes, ele era gravado logo no início: uma atualização sem texto (ou um
    // erro adiante) a consumia para sempre, porque o Telegram não a reenvia.
    if len(update.message.text) == 0 {
        s.offset = update.update_id + 1
        telegram_save_offset(s)
        return {}, false
    }

    fmt.printf("[Telegram] Mensagem recebida de chat %d: %s\n", s.chat_id, update.message.text)

    msg := agnt_types.Message {
        role = .User,
        content = strings.clone(update.message.text),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }

    // Só consome a atualização depois de ter uma mensagem pronta.
    s.offset = update.update_id + 1
    telegram_save_offset(s)

    return msg, true
}

make_telegram_channel :: proc(token: string, api_base_override: string = "") -> agnt_ports.Channel {
    data := new(Telegram_Channel)
    data.token = token
    // Permite apontar para um servidor Bot API próprio (ou mock em testes).
    data.api_base = len(api_base_override) > 0 ? api_base_override : "https://api.telegram.org/bot"
    data.offset = 0
    data.chat_id = 0
    if home, home_ok := os.lookup_env("HOME", context.allocator); home_ok {
        defer delete(home)
        p, _ := filepath.join({home, ".agnt/workspace/telegram_offset"}, context.allocator)
        data.state_path = p
        telegram_load_offset(data)
    }

    return agnt_ports.Channel {
        data = data,
        send = telegram_send,
        poll = telegram_poll,
    }
}
