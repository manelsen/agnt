package providers

import "../../agnt_types"
import "../../agnt_ports"
import "core:fmt"
import "core:time"
import "core:os"
import "core:encoding/json"
import "core:strings"
import "core:path/filepath"

Compatible_Provider :: struct {
    api_key:  string,
    api_base: string,
    model:    string,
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
    }

    desc := os.Process_Desc {
        command = cmd,
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil {
        fmt.println("[Compat Error] Falha ao executar curl:", err)
        return {}, false
    }
    defer delete(stdout)
    defer delete(stderr)

    if state.exit_code != 0 {
        fmt.println("[Compat Error] Curl falhou com código:", state.exit_code)
        return {}, false
    }

    // `json.unmarshal` não libera nada: strings e slices precisam ser
    // destruídos explicitamente, inclusive no caminho de sucesso.
    resp_data: Completion_Response
    defer free_completion_response(&resp_data)
    unmarshal_err := json.unmarshal(stdout, &resp_data)
    if unmarshal_err != nil {
        fmt.println("[Compat Error] Falha ao parsear JSON:", unmarshal_err)
        fmt.printf("[Debug Raw Resp] %s\n", string(stdout))
        return {}, false
    }

    if len(resp_data.choices) == 0 {
        fmt.println("[Compat Error] Resposta sem choices.")
        fmt.printf("[Debug Raw Resp] %s\n", string(stdout))
        return {}, false
    }

    resp_msg := resp_data.choices[0].message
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
    }
}
