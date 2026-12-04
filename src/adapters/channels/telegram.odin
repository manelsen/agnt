package channels

import "../../agnt_types"
import "../../agnt_ports"
import "../../agnt_util"
import "core:fmt"
import "core:os"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:time"
import "core:strconv"
import "core:unicode/utf8"
import "core:path/filepath"

Telegram_Channel :: struct {
    token:     string,
    offset:    int,
    chat_id:   i64,
    api_base:  string,
    state_path: string, // offset persistido entre execuções
    workspace_path: string, // raiz do workspace para downloads

    // Backoff de rede: a API do Telegram cai e volta, e sem isto o agente
    // martelava `getUpdates` em loop fechado enquanto o erro durasse.
    failures:          int,
    next_attempt_at:   time.Time,

    // Progresso das tool calls numa única mensagem editada. A janela é de 10
    // linhas; o restante fica no session.json.
    progress_enabled:    bool,
    progress_message_id: int,
    progress_last_edit:  time.Time,
    progress_lock:       sync.Mutex,
}

// Espera mínima entre tentativas depois de uma falha: 1 s, 2 s, 4 s... até 30 s.
TELEGRAM_BACKOFF_MAX :: 30 * time.Second

// Janela visível do progresso. O Telegram aceita 4096 caracteres por edição;
// 10 linhas resumidas cabem com folga mesmo com nomes de tool longos.
TELEGRAM_PROGRESS_WINDOW :: 10

// Evita uma edição por tool em rajada. O estado final ignora o throttle.
TELEGRAM_PROGRESS_EDIT_INTERVAL :: 1200 * time.Millisecond

// Coalescência de mensagens do usuário. Sem ela, cada mensagem de uma rajada
// vira um turno e o agente responde uma por uma — inclusive cada pedaço de um
// texto longo que o cliente do Telegram dividiu em mensagens de 4096
// caracteres. As partes não chegam garantidamente no mesmo getUpdates, então
// a espera se renova a cada parte nova (debounce), até um teto absoluto.
//
// Espera (s) depois de uma parte comum.
TELEGRAM_COALESCE_IDLE_SECONDS :: 2
// Espera (s) depois de uma parte com tamanho de corte: quase certamente há
// continuação a caminho.
TELEGRAM_COALESCE_SPLIT_SECONDS :: 5
// Parte com pelo menos tantas runas é tratada como pedaço de um texto dividido.
// O cliente corta em 4096 unidades UTF-16; a margem cobre o corte em espaço.
TELEGRAM_SPLIT_THRESHOLD :: 3500
// Teto da coalescência inteira, para uma conversa contínua não adiar o turno
// indefinidamente.
TELEGRAM_COALESCE_MAX :: 30 * time.Second

// Quantos segundos esperar por mais partes depois de uma com `last_runes` runas.
telegram_coalesce_wait :: proc(last_runes: int) -> int {
    if last_runes >= TELEGRAM_SPLIT_THRESHOLD do return TELEGRAM_COALESCE_SPLIT_SECONDS
    return TELEGRAM_COALESCE_IDLE_SECONDS
}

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

Telegram_Message :: struct {
    message_id: int,
    from: struct {
        id: i64,
    },
    chat: struct {
        id: i64,
    },
    text: string,
    caption: string,
    document: Telegram_Document,
    photo: []Telegram_Photo_Size,
    audio: Telegram_Audio,
    video: Telegram_Video,
    voice: Telegram_Voice,
    animation: Telegram_Animation,
}

Telegram_Update :: struct {
    update_id: int,
    message: Telegram_Message,
}

Update_Response :: struct {
    ok:     bool,
    result: []Telegram_Update,
}

// `json.unmarshal` aloca `result` e o texto de cada update. O valor zero é
// seguro, então este destroy também serve para o caminho de erro parcial.
telegram_update_destroy :: proc(r: ^Update_Response) {
    for &update in r.result {
        telegram_message_destroy(&update.message)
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
telegram_post_payload :: proc(s: ^Telegram_Channel, url: string, payload: string) -> (ok: bool, status: int, message_id: int) {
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
        return false, 0, 0
    }

    status = resp.status
    if resp.status >= 400 {
        fmt.printf("[Telegram Error] sendMessage falhou com HTTP %d\n", resp.status)
        if len(resp.body) > 0 {
            fmt.printf("Corpo: %s\n", string(resp.body))
        }
        return false, status, 0
    }

    resp_data: SendMessage_Response
    unmarshal_err := json.unmarshal(resp.body, &resp_data)
    defer telegram_send_message_destroy(&resp_data)
    if unmarshal_err == nil {
        if resp_data.ok {
            fmt.printf("[Telegram API] Mensagem #%d enviada com sucesso.\n", resp_data.result.message_id)
            return true, status, resp_data.result.message_id
        }
        fmt.printf("[Telegram API Error] %s\n", resp_data.description)
        return false, status, 0
    }
    return false, status, 0
}

// Envia um pedaço. `html` é o resultado de `Markdown_To_Telegram_HTML`;
// `raw` é o Markdown original e serve de fallback literal se o Telegram
// recusar as entidades HTML com 400.
telegram_post :: proc(s: ^Telegram_Channel, url, raw, html: string) -> bool {
    escaped_html := agnt_util.json_escape(html)
    defer delete(escaped_html)
    payload := fmt.aprintf(`{{"chat_id": %d, "text": "%s", "parse_mode": "HTML"}}`, s.chat_id, escaped_html)
    defer delete(payload)

    ok, status, _ := telegram_post_payload(s, url, payload)
    if ok do return true
    if status != 400 do return false

    // Fallback estrito: se o parser HTML recusar, manda o texto cru sem
    // parse_mode. Perder formatação é melhor que perder a resposta.
    fmt.println("[Telegram] HTML recusado; reenviando como texto puro.")
    escaped_raw := agnt_util.json_escape(raw)
    defer delete(escaped_raw)
    plain := fmt.aprintf(`{{"chat_id": %d, "text": "%s"}}`, s.chat_id, escaped_raw)
    defer delete(plain)
    plain_ok, _, _ := telegram_post_payload(s, url, plain)
    return plain_ok
}

@(private)
telegram_post_rich :: proc(s: ^Telegram_Channel, url, html: string) -> bool {
    escaped_html := agnt_util.json_escape(html)
    defer delete(escaped_html)
    payload := fmt.aprintf(`{{"chat_id": %d, "rich_message": {{"html": "%s"}}}}`, s.chat_id, escaped_html)
    defer delete(payload)
    ok, _, _ := telegram_post_payload(s, url, payload)
    return ok
}

// Formata a janela rolante. Só nome, status e tamanho: nem argumentos nem
// saída bruta entram no Telegram.
@(private)
telegram_progress_text :: proc(update: agnt_ports.Tool_Progress) -> string {
    b := strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&b, "⏳ Progresso · rodada %d/%d · %d ferramenta(s)\n",
        update.round, update.max_rounds, update.total)
    start := max(0, len(update.lines) - TELEGRAM_PROGRESS_WINDOW)
    for i in start ..< len(update.lines) {
        line := update.lines[i]
        fmt.sbprintf(&b, "%s %s · %s\n",
            line.success ? "✓" : "✗", line.tool, line.summary)
    }
    if update.done do strings.write_string(&b, "\n✅ turno concluído")
    return strings.to_string(b)
}

@(private)
telegram_progress :: proc(self: rawptr, update: agnt_ports.Tool_Progress) -> bool {
    s := cast(^Telegram_Channel)self
    sync.mutex_lock(&s.progress_lock)
    defer sync.mutex_unlock(&s.progress_lock)

    if !s.progress_enabled || s.chat_id == 0 do return false

    // Throttle: uma edição por rajada. O evento final (`done`) não é
    // descartado, para a janela terminar no estado correto.
    if !update.done && s.progress_message_id != 0 &&
       time.since(s.progress_last_edit) < TELEGRAM_PROGRESS_EDIT_INTERVAL {
        return true
    }

    text := telegram_progress_text(update)
    escaped := agnt_util.json_escape(text)
    defer delete(escaped)

    edit := s.progress_message_id != 0
    method := edit ? "editMessageText" : "sendMessage"
    url := strings.concatenate({s.api_base, s.token, "/", method})
    defer delete(url)

    payload: string
    if edit {
        payload = fmt.aprintf(`{{"chat_id": %d, "message_id": %d, "text": "%s"}}`,
            s.chat_id, s.progress_message_id, escaped)
    } else {
        payload = fmt.aprintf(`{{"chat_id": %d, "text": "%s"}}`, s.chat_id, escaped)
    }
    defer delete(payload)

    ok, _, message_id := telegram_post_payload(s, url, payload)
    if !ok && edit {
        // A mensagem pode ter sido apagada ou expirado; a próxima tentativa
        // vira uma mensagem nova em vez de perder o progresso.
        s.progress_message_id = 0
        return false
    }
    if !ok do return false
    if message_id != 0 do s.progress_message_id = message_id
    s.progress_last_edit = time.now()
    return true
}

@(private)
telegram_set_progress :: proc(self: rawptr, enabled: bool) -> bool {
    s := cast(^Telegram_Channel)self
    sync.mutex_lock(&s.progress_lock)
    defer sync.mutex_unlock(&s.progress_lock)
    s.progress_enabled = enabled
    if !enabled do s.progress_message_id = 0
    return true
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

Telegram_Batch :: struct {
    chat_id:     i64,
    next_offset: int,
    text:        strings.Builder,
    count:       int,
    last_runes:  int, // tamanho da última parte de texto; 0 para arquivos
    command:     bool,
    stop:        bool,
}

// Consome uma atualização. O offset avança só até o último item consumido;
// comando ou chat diferente no meio da rajada fica para o próximo poll.
@(private)
telegram_batch_add :: proc(s: ^Telegram_Channel, b: ^Telegram_Batch, update: Telegram_Update) {
    if b.stop do return
    b.next_offset = update.update_id + 1

    chat := update.message.chat.id
    if b.chat_id == 0 {
        b.chat_id = chat
        s.chat_id = chat
    }
    if chat != b.chat_id {
        b.next_offset = update.update_id
        b.stop = true
        return
    }

    text := update.message.text
    if len(text) == 0 {
        if info, has := telegram_file_info(update.message); has {
            if telegram_append_file(s, &b.text, info, update.message.caption) {
                b.count += 1
                b.last_runes = 0
            }
        }
        return
    }

    trimmed := strings.trim_space(text)
    if strings.has_prefix(trimmed, "/") {
        if b.count == 0 {
            strings.write_string(&b.text, text)
            b.count = 1
            b.command = true
        } else {
            // Comando no meio de uma rajada não pode virar parte do texto.
            b.next_offset = update.update_id
        }
        b.stop = true
        return
    }

    if b.count > 0 do strings.write_byte(&b.text, '\n')
    strings.write_string(&b.text, text)
    b.count += 1
    b.last_runes = utf8.rune_count_in_string(text)
}

// Um getUpdates. `ok=false` é falha de rede/API; `result` vazio com `ok=true`
// é uma resposta válida sem novidades.
@(private)
telegram_fetch_updates :: proc(s: ^Telegram_Channel, timeout_seconds: int) -> (Update_Response, bool) {
    url := strings.concatenate({
        s.api_base, s.token, "/getUpdates",
        fmt.tprintf("?offset=%d&timeout=%d", s.offset, timeout_seconds),
    })
    defer delete(url)

    resp, http_err := agnt_util.http_do({
        method  = "GET",
        url     = url,
        timeout = time.Duration(timeout_seconds + 5) * time.Second,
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
        telegram_reset_backoff(s)
        return {}, true
    }

    resp_data: Update_Response
    unmarshal_err := json.unmarshal(resp.body, &resp_data)
    if unmarshal_err != nil {
        fmt.println("[Telegram Error] Failed to parse JSON from getUpdates:", unmarshal_err)
        telegram_update_destroy(&resp_data)
        return {}, false
    }

    if !resp_data.ok {
        fmt.printf("[Telegram Error] API returned ok=false (resposta: %s)\n", string(resp.body)[:min(len(resp.body),300)])
        telegram_update_destroy(&resp_data)
        telegram_note_failure(s)
        return {}, false
    }

    telegram_reset_backoff(s)
    return resp_data, true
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
    updates, ok := telegram_fetch_updates(s, 30)
    if !ok do return {}, false
    defer telegram_update_destroy(&updates)

    batch := Telegram_Batch {
        next_offset = s.offset,
        text        = strings.builder_make(),
    }
    defer strings.builder_destroy(&batch.text)

    for update in updates.result {
        telegram_batch_add(s, &batch, update)
    }

    // Se veio texto e não é comando, segue juntando enquanto chegarem partes
    // novas. Cada espera é um long poll curto: volta assim que a próxima parte
    // chega, e só termina a rajada depois de um intervalo sem novidade.
    if batch.count > 0 && !batch.command && !batch.stop {
        started := time.now()
        for !batch.stop && time.since(started) < TELEGRAM_COALESCE_MAX {
            // O próximo getUpdates precisa começar DEPOIS do que já foi
            // consumido; senão a mesma rajada seria anexada duas vezes.
            s.offset = batch.next_offset
            before := batch.next_offset
            more, more_ok := telegram_fetch_updates(s, telegram_coalesce_wait(batch.last_runes))
            if !more_ok do break
            for update in more.result {
                telegram_batch_add(s, &batch, update)
            }
            telegram_update_destroy(&more)
            if batch.next_offset == before do break
        }
    }

    s.offset = batch.next_offset
    telegram_save_offset(s)

    if batch.count == 0 do return {}, false

    content := strings.clone(strings.to_string(batch.text))
    // Cada turno novo ganha uma mensagem de progresso própria; a anterior
    // permanece no histórico do chat. O poll roda em outra thread, então o
    // reset usa o mesmo lock da edição.
    sync.mutex_lock(&s.progress_lock)
    s.progress_message_id = 0
    sync.mutex_unlock(&s.progress_lock)

    fmt.printf("[Telegram] Mensagem recebida de chat %d: %s\n", s.chat_id, content)

    return agnt_types.Message {
        role = .User,
        content = content,
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }, true
}

make_telegram_channel :: proc(
    token: string,
    api_base_override: string = "",
    workspace_path_override: string = "",
) -> agnt_ports.Channel {
    data := new(Telegram_Channel)
    data.token = token
    // Permite apontar para um servidor Bot API próprio (ou mock em testes).
    data.api_base = len(api_base_override) > 0 ? api_base_override : "https://api.telegram.org/bot"
    data.offset = 0
    data.chat_id = 0
    data.progress_enabled = true

    workspace_path := workspace_path_override
    derived_workspace: string
    if len(workspace_path) == 0 {
        if home, home_ok := os.lookup_env("HOME", context.allocator); home_ok {
            defer delete(home)
            derived_workspace = strings.concatenate({home, "/.agnt/workspace"}, context.allocator)
            workspace_path = derived_workspace
        }
    }
    if len(workspace_path) > 0 {
        data.workspace_path = strings.clone(workspace_path)
        p, _ := filepath.join({data.workspace_path, "telegram_offset"}, context.allocator)
        data.state_path = p
        telegram_load_offset(data)
    }
    if len(derived_workspace) > 0 do delete(derived_workspace)

    return agnt_ports.Channel {
        data = data,
        send = telegram_send,
        poll = telegram_poll,
        progress = telegram_progress,
        set_progress = telegram_set_progress,
    }
}
