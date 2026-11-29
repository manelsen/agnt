package providers

import "../../agnt_types"
import "../../agnt_ports"
import "core:fmt"
import "core:time"
import "core:os"
import "core:encoding/json"
import "core:strings"
import "core:path/filepath"
import "core:strconv"

Compatible_Provider :: struct {
    api_key:    string,
    api_base:   string,
    model:      string,
    last_error: string,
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

    strings.write_string(&buf, "}")
    
    final_payload := strings.to_string(buf)
    
    // Payload vai por arquivo temporário. `curl` só sabe ler de arquivo via `@`.
    tmp_dir, _ := os.temp_directory(context.allocator)
    defer delete(tmp_dir)
    tmp_name := fmt.tprintf("agnt_req_%d.json", time.now()._nsec)
    tmp_file, _ := filepath.join({tmp_dir, tmp_name}, context.allocator)
    defer delete(tmp_file)
    if write_err := os.write_entire_file(tmp_file, transmute([]byte)final_payload); write_err != nil {
        compatible_set_error(s, fmt.tprintf("falha ao gravar payload temporário: %v", write_err))
        fmt.println("[Compat Error] Falha ao escrever o payload temporário:", write_err)
        return {}, false
    }
    defer os.remove(tmp_file)

    // --- EXECUÇÃO CURL ---
    auth_header := strings.concatenate({"Authorization: Bearer ", s.api_key})
    defer delete(auth_header)

    fmt.printf("[Compat Provider] Solicitando completamento em %s (%s)...\n", s.api_base, s.model)

    curl_data := fmt.tprintf("@%s", tmp_file)
    cmd := []string {
        "curl", "-s", "-X", "POST", s.api_base,
        "-H", "Content-Type: application/json",
        "-H", auth_header,
        "-d", curl_data,
        // Timeout evita travar para sempre se o provedor não responder.
        "--max-time", "180",
        // Acrescenta o status HTTP ao final, para distinguir erro de API
        // (401, 404, 429...) de falha de rede.
        "-w", "\n%{http_code}",
    }

    desc := os.Process_Desc {
        command = cmd,
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil {
        compatible_set_error(s, fmt.tprintf("falha ao executar curl: %v (o curl está instalado?)", err))
        fmt.println("[Compat Error] Falha ao executar curl:", err)
        return {}, false
    }
    defer delete(stdout)
    defer delete(stderr)

    if state.exit_code != 0 {
        // curl: 6 = DNS, 7 = conexão recusada, 28 = timeout, 35 = TLS
        hint := ""
        switch state.exit_code {
        case 6:  hint = " (não foi possível resolver o host)"
        case 7:  hint = " (conexão recusada — o servidor está no ar?)"
        case 28: hint = " (timeout aguardando resposta)"
        case 35: hint = " (falha de TLS)"
        }
        compatible_set_error(s, fmt.tprintf("falha de rede ao chamar %s (curl %d)%s", s.api_base, state.exit_code, hint))
        fmt.printf("[Compat Error] Falha de rede (curl %d)%s.\n", state.exit_code, hint)
        if len(stderr) > 0 do fmt.printf("[Compat Error] %s\n", strings.trim_space(string(stderr)))
        return {}, false
    }

    // Separa o corpo da resposta do status HTTP que o curl anexou.
    body := string(stdout)
    http_status := 0
    if nl := strings.last_index_byte(body, '\n'); nl >= 0 {
        if v, ok := strconv.parse_int(strings.trim_space(body[nl + 1:])); ok {
            http_status = v
            body = body[:nl]
        }
    }

    if http_status >= 400 {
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
        return {}, false
    }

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

make_compatible_provider :: proc(api_base: string, api_key: string, model: string) -> agnt_ports.Provider {
    data := new(Compatible_Provider)
    data.api_key = api_key
    data.api_base = api_base
    data.model = model
    
    return agnt_ports.Provider {
        data = data,
        complete = compatible_complete,
        last_error = compatible_last_error,
    }
}
