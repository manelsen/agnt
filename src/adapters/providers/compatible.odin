package providers

import "../../agnt_types"
import "../../agnt_ports"
import "core:fmt"
import "core:time"
import "core:os"
import "core:encoding/json"
import "core:strings"
import "../../agnt_util"

// Recebe cada pedaço de texto da resposta conforme chega do provedor.
On_Content_Chunk :: #type proc(user_data: rawptr, chunk: string)

// Chamado uma vez quando o streaming termina.
On_Stream_End :: #type proc(user_data: rawptr)

Compatible_Provider :: struct {
    api_key:    string,
    api_base:   string,
    model:      string,
    last_error: string,

    // Opcional: quando definido, a requisição pede `stream: true` e cada
    // pedaço é entregue aqui (o texto também é acumulado no retorno).
    on_content_chunk: On_Content_Chunk,
    on_stream_end:    On_Stream_End,
    chunk_user_data:  rawptr,

    // Quantas tentativas fazer em erro transitório (429, 5xx, rede).
    retry: Retry_Policy,
}

// Guarda a última mensagem de erro para o chamador exibir algo útil.
compatible_set_error :: proc(s: ^Compatible_Provider, msg: string) {
    if len(s.last_error) > 0 do delete(s.last_error)
    s.last_error = strings.clone(msg)
}

compatible_last_error :: proc(self: rawptr) -> string {
    s := cast(^Compatible_Provider)self
    return s.last_error
}

// Liga o streaming de texto no terminal para este provedor.
enable_cli_streaming :: proc(p: ^agnt_ports.Provider) {
    if p == nil do return
    s := cast(^Compatible_Provider)p.data
    s.on_content_chunk = cli_stream_chunk
    s.on_stream_end = cli_stream_end
    s.chunk_user_data = nil
}

// Fecha a linha depois do streaming e avisa o canal de que o texto já saiu.
cli_stream_end :: proc(user_data: rawptr) {
    fmt.println()
    _ = os.flush(os.stdout)
    agnt_util.stream_displayed = true
}

// Escreve o pedaço recebido direto no terminal (sem quebra de linha).
cli_stream_chunk :: proc(user_data: rawptr, chunk: string) {
    fmt.print(chunk)
    _ = os.flush(os.stdout)
}

// Dica de "estou trabalhando" impressa antes de cada requisição, para o
// usuário não achar que o CLI travou enquanto o modelo responde.
compatible_status_hint :: proc(self: rawptr) {
    s := cast(^Compatible_Provider)self
    fmt.printf("[%s] pensando... (%s)\n", s.model, s.api_base)
    _ = os.flush(os.stdout)
}

compatible_complete :: proc(self: rawptr, session: ^agnt_types.Session, tools: []agnt_ports.Tool, extra_system: []agnt_types.Message) -> (agnt_types.Message, bool) {
    s := cast(^Compatible_Provider)self

    // --- MANUAL JSON BUILDING (ZERO sbprintf for data to avoid % issues) ---
    buf := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&buf)

    strings.write_string(&buf, `{"model":"`)
    strings.write_string(&buf, s.model)
    strings.write_string(&buf, `","messages":[`)
    
    first_msg := true

    // Extra System Messages
    for msg in extra_system {
        if !first_msg do strings.write_string(&buf, ",")
        first_msg = false
        
        strings.write_string(&buf, `{"role":"system","content":"`)
        escaped := json_escape_utf8(msg.content)
        strings.write_string(&buf, escaped)
        delete(escaped)
        strings.write_string(&buf, `"}`)
    }

    // Session Messages
    for msg in session.messages {
        if !first_msg do strings.write_string(&buf, ",")
        first_msg = false

        role_str := ""
        switch msg.role {
        case .System:    role_str = "system"
        case .User:      role_str = "user"
        case .Assistant: role_str = "assistant"
        case .Tool:      role_str = "tool"
        }

        strings.write_string(&buf, `{"role":"`)
        strings.write_string(&buf, role_str)
        strings.write_string(&buf, `"`)

        if len(msg.tool_call_id) > 0 {
            strings.write_string(&buf, `,"tool_call_id":"`)
            strings.write_string(&buf, msg.tool_call_id)
            strings.write_string(&buf, `"`)
        }

        if len(msg.tool_calls) > 0 {
            strings.write_string(&buf, `,"content":null`)
            strings.write_string(&buf, `,"tool_calls":[`)
            for tc, i in msg.tool_calls {
                if i > 0 do strings.write_string(&buf, ",")
                strings.write_string(&buf, `{"id":"`)
                strings.write_string(&buf, tc.id)
                strings.write_string(&buf, `","type":"function","function":{"name":"`)
                strings.write_string(&buf, tc.function.name)
                strings.write_string(&buf, `","arguments":"`)
                esc_args := json_escape_utf8(tc.function.arguments)
                strings.write_string(&buf, esc_args)
                delete(esc_args)
                strings.write_string(&buf, `"}}`)
            }
            strings.write_string(&buf, "]")
        } else {
            strings.write_string(&buf, `,"content":"`)
            escaped := json_escape_utf8(msg.content)
            strings.write_string(&buf, escaped)
            delete(escaped)
            strings.write_string(&buf, `"`)
        }

        // Streaming só quando alguém vai consumir os pedaços: caso contrário o
    // provedor devolveria SSE e o parse do JSON final quebraria.
    if s.on_content_chunk != nil {
        strings.write_string(&buf, `,"stream":true`)
    }

    strings.write_string(&buf, "}")
    }
    strings.write_string(&buf, "]")

    // 3. Tools
    if len(tools) > 0 {
        strings.write_string(&buf, `,"tool_choice":"auto"`)
        strings.write_string(&buf, `,"tools":[`)
        for t, i in tools {
            if i > 0 do strings.write_string(&buf, ",")
            strings.write_string(&buf, `{"type":"function","function":{"name":"`)
            strings.write_string(&buf, t.name)
            strings.write_string(&buf, `","description":"`)
            desc_esc := json_escape_utf8(t.description)
            strings.write_string(&buf, desc_esc)
            delete(desc_esc)
            strings.write_string(&buf, `","parameters":`)
            strings.write_string(&buf, t.parameters_json) // parâmetros já são JSON
            strings.write_string(&buf, `}}`)
        }
        strings.write_string(&buf, "]")
    }

    // Streaming só quando alguém vai consumir os pedaços: caso contrário o
    // provedor devolveria SSE e o parse do JSON final quebraria.
    if s.on_content_chunk != nil {
        strings.write_string(&buf, `,"stream":true`)
    }

    strings.write_string(&buf, "}")
    
    final_payload := strings.to_string(buf)
    when #config(DEBUG_PAYLOAD, false) {
        fmt.printf("[DBG payload] %d bytes, %d mensagens, %d no histórico\n",
            len(final_payload), len(session.messages) + len(extra_system), len(session.messages))
    }
    
    // O header de autorização é montado aqui e vive só nesta função: não vai
    // para argv, não vai para arquivo e não fica em variável global.
    auth_header := strings.concatenate({"Bearer ", s.api_key}, context.temp_allocator)

    fmt.printf("[Compat Provider] Solicitando completamento em %s (%s)...\n", s.api_base, s.model)

    // O payload vai no corpo da requisição em memória. Antes ele precisava de
    // arquivo temporário porque `curl` só lia corpo de arquivo (`-d @path`).
    req := agnt_util.Http_Request {
        method  = "POST",
        url     = s.api_base,
        body    = final_payload,
        timeout = 180 * time.Second,
        headers = []agnt_util.Header {
            // O token nunca sai do processo: sem argv, sem arquivo, sem env.
            {"Authorization", auth_header},
            {"Content-Type", "application/json"},
        },
    }

    if s.on_content_chunk != nil {
        return compatible_streaming_with_retry(s, req)
    }
    return compatible_complete_with_retry(s, req)
}


// Uma tentativa. Devolve também se o erro é retentável, para o wrapper decidir.
compatible_complete_once :: proc(s: ^Compatible_Provider, req: agnt_util.Http_Request) -> (msg: agnt_types.Message, ok: bool, retryable: bool) {
    resp, http_err := agnt_util.http_do(req)
    defer agnt_util.http_response_destroy(&resp)

    if http_err != .None {
        hint, can_retry := describe_network_error(http_err)
        compatible_set_error(s, fmt.tprintf("falha de rede ao chamar %s%s", s.api_base, hint))
        fmt.printf("[Compat Error] Falha de rede ao chamar %s%s.\n", s.api_base, hint)
        return {}, false, can_retry
    }

    body := string(resp.body)
    if resp.status >= 400 {
        classify_http_error(s, resp.status, body)
        return {}, false, classify_retryable(resp.status, 0)
    }

    reply, parse_ok := parse_completion_body(s, body)
    if !parse_ok do return {}, false, false
    return reply, true, false
}

// Repete enquanto o erro for transitório, respeitando o número de tentativas.
compatible_complete_with_retry :: proc(s: ^Compatible_Provider, req: agnt_util.Http_Request) -> (agnt_types.Message, bool) {
    policy := s.retry
    if policy.max_attempts <= 0 do policy = DEFAULT_RETRY_POLICY

    attempt := 1
    for attempt <= policy.max_attempts {
        msg, ok, retryable := compatible_complete_once(s, req)
        if ok do return msg, true
        if !retryable || attempt == policy.max_attempts do return {}, false

        delay := retry_delay(policy, attempt, u64(time.now()._nsec))
        fmt.printf("[Compat] tentativa %d/%d em %v (falha transitória)\n",
            attempt + 1, policy.max_attempts, delay)
        time.sleep(delay)
        attempt += 1
    }
    return {}, false
}

// Traduz um erro de rede em dica acionável e diz se vale repetir.
//
// Substitui a tabela de `exit_code` do curl: antes a distinção vinha do código
// de saída (6 = DNS, 28 = timeout...), agora vem do erro tipado do cliente.
describe_network_error :: proc(e: agnt_util.Http_Error) -> (hint: string, retryable: bool) {
    switch e {
    case .Bad_Url:            return " (URL inválida — confira api_base)", false
    case .Unsupported_Scheme: return " (só http:// e https:// são suportados)", false
    case .Tls_Unavailable:    return " (libssl não encontrada nesta máquina)", false
    case .Dns:                return " (não foi possível resolver o host)", true
    case .Connect:            return " (conexão recusada — o servidor está no ar?)", true
    case .Tls_Handshake:      return " (falha de TLS — certificado ou protocolo)", false
    case .Timeout:            return " (timeout aguardando resposta)", true
    case .Protocol:           return " (resposta HTTP malformada)", true
    case .Too_Large:          return " (resposta grande demais)", false
    case .Too_Many_Redirects: return " (redirects em excesso)", false
    case .Closed:             return " (conexão fechada antes da resposta)", true
    case .None:               return "", false
    }
    return "", false
}


// Traduz um status HTTP de erro em mensagem acionável (usado nos dois caminhos).
classify_http_error :: proc(s: ^Compatible_Provider, http_status: int, body: string) {
    detail := strings.trim_space(body)
    if len(detail) > 400 do detail = detail[:400]
    hint := ""
    switch http_status {
    case 401, 403: hint = " — verifique a API key (rode ./agnt --setup)"
    case 404:      hint = " — verifique a URL base e o nome do modelo"
    case 429:      hint = " — limite de requisições atingido, tente de novo em instantes"
    case 400:      hint = " — requisição rejeitada pelo provedor"
    }
    if detail == "" do detail = "(corpo vazio)"
    compatible_set_error(s, fmt.tprintf("HTTP %d%s: %s", http_status, hint, detail))
    fmt.printf("[Compat Error] HTTP %d%s\n", http_status, hint)
    fmt.printf("[Compat Error] Resposta do provedor: %s\n", detail)
}

// Converte o corpo de uma resposta completa (`choices[0].message`) em Message.
// Compartilhado entre o caminho normal e o fallback do streaming.
parse_completion_body :: proc(s: ^Compatible_Provider, body: string) -> (agnt_types.Message, bool) {
    // `json.unmarshal` não libera nada: strings e slices precisam ser
    // destruídos explicitamente, inclusive no caminho de sucesso.
    resp_data: Completion_Response
    defer free_completion_response(&resp_data)
    unmarshal_err := json.unmarshal(transmute([]byte)body, &resp_data)
    if unmarshal_err != nil {
        preview := body
        if len(preview) > 400 do preview = preview[:400]
        compatible_set_error(s, fmt.tprintf("resposta não é JSON válido (%v): %s", unmarshal_err, preview))
        fmt.printf("[Compat Error] Falha ao parsear JSON: %v\n", unmarshal_err)
        fmt.printf("[Compat Error] Resposta bruta: %s\n", preview)
        return {}, false
    }

    if len(resp_data.choices) == 0 {
        preview := body
        if len(preview) > 400 do preview = preview[:400]
        compatible_set_error(s, fmt.tprintf("resposta sem 'choices': %s", preview))
        fmt.println("[Compat Error] Resposta sem choices.")
        fmt.printf("[Compat Error] Resposta bruta: %s\n", preview)
        return {}, false
    }

    resp_msg := resp_data.choices[0].message
    // `free_completion_response` (defer) libera o buffer do JSON: o conteúdo
    // precisa ser copiado, não apenas referenciado.
    reply := agnt_types.Message {
        role = .Assistant,
        content = strings.clone(resp_msg.content),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }

    for tc in resp_msg.tool_calls {
        append(&reply.tool_calls, agnt_types.Tool_Call {
            id = strings.clone(tc.id),
            type = strings.clone(tc.type),
            function = {
                name = strings.clone(tc.function.name),
                arguments = strings.clone(tc.function.arguments),
            },
        })
    }

    return reply, true
}

// Libera a memória que `json.unmarshal` alocou em `Completion_Response`.
free_completion_response :: proc(r: ^Completion_Response) {
    free_str :: proc(s: string) {
        if len(s) > 0 do delete(s)
    }

    for i in 0 ..< len(r.choices) {
        msg := &r.choices[i].message
        free_str(msg.role)
        free_str(msg.content)
        for t in 0 ..< len(msg.tool_calls) {
            tc := &msg.tool_calls[t]
            free_str(tc.id)
            free_str(tc.type)
            free_str(tc.function.name)
            free_str(tc.function.arguments)
        }
        if len(msg.tool_calls) > 0 do delete(msg.tool_calls)
    }
    if len(r.choices) > 0 do delete(r.choices)
}

// Auxiliar para escapar strings JSON mantendo UTF-8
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
        case:
            // JSON exige que todos os caracteres de controle (< 0x20) sejam escapados
            if r < 0x20 || r == 0x7F {
                fmt.sbprintf(&b, "\\u%04x", u32(r))
            } else {
                strings.write_rune(&b, r)
            }
        }
    }
    return strings.to_string(b)
}


// Executa o curl em modo streaming e entrega cada pedaço de texto ao hook.
//
// O corpo vem como Server-Sent Events (`data: {...}` por linha). Ao final,
// devolve uma mensagem .Assistant com o texto acumulado — o chamador trata o
// resultado exatamente como no modo sem streaming.
// Retry para o caminho de streaming. Cuidado especial: se o texto já começou a
// aparecer para o usuário, repetir duplicaria o conteúdo na tela — nesse caso,
// não retenta mesmo que o erro seja transitório.
compatible_streaming_with_retry :: proc(s: ^Compatible_Provider, req: agnt_util.Http_Request) -> (agnt_types.Message, bool) {
    policy := s.retry
    if policy.max_attempts <= 0 do policy = DEFAULT_RETRY_POLICY

    attempt := 1
    for attempt <= policy.max_attempts {
        msg, ok, retryable, emitted := compatible_streaming_once(s, req)
        if ok do return msg, true
        if !retryable || emitted || attempt == policy.max_attempts do return {}, false

        delay := retry_delay(policy, attempt, u64(time.now()._nsec))
        fmt.printf("[Compat] tentativa %d/%d em %v (streaming falhou antes do primeiro texto)\n",
            attempt + 1, policy.max_attempts, delay)
        time.sleep(delay)
        attempt += 1
    }
    return {}, false
}

// Libera tudo que uma `Message` construída pelo provider possui. Sem isto, o
// caminho de descarte (streaming sem conteúdo) vazava o conteúdo e as tool
// calls a cada turno.
message_destroy :: proc(msg: ^agnt_types.Message) {
    if len(msg.content) > 0 do delete(msg.content)
    for tc in msg.tool_calls {
        if len(tc.id) > 0 do delete(tc.id)
        if len(tc.type) > 0 do delete(tc.type)
        if len(tc.function.name) > 0 do delete(tc.function.name)
        if len(tc.function.arguments) > 0 do delete(tc.function.arguments)
    }
    delete(msg.tool_calls)
    msg^ = {}
}

// Estado compartilhado entre o cliente HTTP e o acumulador SSE durante o
// streaming: cada pedaço de corpo vai para o acumulador, para o buffer bruto
// (fallback de JSON completo) e, se virou texto, para o hook do canal.
Stream_State :: struct {
    s:         ^Compatible_Provider,
    acc:       ^agnt_util.SSE_Accumulator,
    collected: ^strings.Builder,
    raw:       ^strings.Builder,
    emitted:   bool,
}

stream_chunk_cb :: proc(user: rawptr, chunk: []byte) -> bool {
    state := cast(^Stream_State)user
    strings.write_bytes(state.raw, chunk)

    text, _ := agnt_util.sse_feed(state.acc, chunk)
    if len(text) > 0 {
        strings.write_string(state.collected, text)
        if state.s.on_content_chunk != nil {
            state.s.on_content_chunk(state.s.chunk_user_data, text)
            state.emitted = true
        }
        delete(text)
    }
    return true
}

compatible_streaming_once :: proc(s: ^Compatible_Provider, req_in: agnt_util.Http_Request) -> (msg_out: agnt_types.Message, ok: bool, retryable: bool, emitted_any: bool) {
    req := req_in

    reply := agnt_types.Message {
        role = .Assistant,
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }

    collected := strings.builder_make(context.allocator)
    // Guarda o corpo bruto: se o provedor ignorar `stream:true` e responder um
    // JSON comum, é dele que a resposta será extraída.
    raw_body := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&raw_body)

    acc: agnt_util.SSE_Accumulator
    defer agnt_util.sse_destroy(&acc)

    // Estado do callback: alimenta o acumulador SSE e o buffer bruto, e repassa
    // cada pedaço de texto ao hook do canal.
    state := Stream_State {
        s       = s,
        acc     = &acc,
        collected = &collected,
        raw     = &raw_body,
    }

    resp, http_err := agnt_util.http_do_stream(req, {}, &state, stream_chunk_cb)
    defer agnt_util.http_response_destroy(&resp)

    emitted := state.emitted

    if http_err != .None {
        hint, can_retry := describe_network_error(http_err)
        compatible_set_error(s, fmt.tprintf("falha de rede ao chamar %s%s", s.api_base, hint))
        fmt.printf("[Compat Error] Falha de rede ao chamar %s%s.\n", s.api_base, hint)
        strings.builder_destroy(&collected)
        return {}, false, can_retry, emitted
    }

    http_status := resp.status
    raw := strings.to_string(raw_body)

    if http_status >= 400 {
        classify_http_error(s, http_status, raw)
        strings.builder_destroy(&collected)
        return {}, false, classify_retryable(http_status, 0), emitted
    }

    reply.content = strings.clone(strings.to_string(collected))
    strings.builder_destroy(&collected)
    // Só anuncia o fim do streaming se algo foi de fato impresso: sem isso o
    // canal acharia que o texto já apareceu e não mostraria a resposta.
    if emitted && s.on_stream_end != nil do s.on_stream_end(s.chunk_user_data)

    if len(reply.content) == 0 && len(reply.tool_calls) == 0 {
        // Provedor pode ter respondido JSON completo mesmo com `stream:true`.
        if fallback, fallback_ok := parse_completion_body(s, raw); fallback_ok {
            message_destroy(&reply) // o fallback substitui este reply vazio
            return fallback, true, false, emitted
        }
        // Descarte: liberar o que já foi alocado antes de devolver erro.
        message_destroy(&reply)
        if len(s.last_error) == 0 {
            compatible_set_error(s, "o provedor encerrou o streaming sem conteúdo (a API suporta stream?)")
        }
        return {}, false, true, emitted // provedor sem suporte a stream: pode ser instabilidade
    }
    return reply, true, false, emitted
}

make_compatible_provider :: proc(api_base: string, api_key: string, model: string) -> agnt_ports.Provider {
    data := new(Compatible_Provider)
    data.api_key = api_key
    data.api_base = api_base
    data.model = model
    data.retry = DEFAULT_RETRY_POLICY
    
    return agnt_ports.Provider {
        data = data,
        complete = compatible_complete,
        last_error = compatible_last_error,
        status_hint = compatible_status_hint,
    }
}
