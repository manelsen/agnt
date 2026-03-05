package providers

import "../../agnt_types"
import "../../agnt_ports"
import "core:fmt"
import "core:time"
import "core:os"
import "core:encoding/json"
import "core:strings"

Compatible_Provider :: struct {
    api_key:  string,
    api_base: string,
    model:    string,
}

compatible_complete :: proc(self: rawptr, session: ^agnt_types.Session, tools: []agnt_ports.Tool) -> (agnt_types.Message, bool) {
    s := cast(^Compatible_Provider)self

    req_json: Request_JSON
    req_json.model = s.model
    req_json.messages = make([dynamic]Message_JSON)
    defer delete(req_json.messages)

    for msg in session.messages {
        role_str: string
        switch msg.role {
        case .System:    role_str = "system"
        case .User:      role_str = "user"
        case .Assistant: role_str = "assistant"
        case .Tool:      role_str = "tool"
        }
        
        m_json := Message_JSON{role = role_str, content = msg.content}
        // Nota: Idealmente aqui deveríamos enviar também os tool_calls anteriores se role == assistant
        append(&req_json.messages, m_json)
    }

    body_base, marshal_err := json.marshal(req_json)
    if marshal_err != nil {
        fmt.println("[Compat Error] Falha ao serializar requisição JSON base:", marshal_err)
        return {}, false
    }
    defer delete(body_base)

    // Build final do JSON (Injetando ferramentas manualmente para segurança)
    final_body_buf := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&final_body_buf)

    // Escreve a base (removendo o último '}' para injetar campos extras)
    base_str := string(body_base)
    strings.write_string(&final_body_buf, base_str[:len(base_str)-1])

    if len(tools) > 0 {
        strings.write_string(&final_body_buf, `,"tools":[`)
        for t, i in tools {
            if i > 0 do strings.write_string(&final_body_buf, ",")
            fmt.sbprintf(&final_body_buf, `{"type":"function","function":{"name":"%s","description":"%s","parameters":%s}}`, 
                         t.name, t.description, t.parameters_json)
        }
        strings.write_string(&final_body_buf, "]")
    }

    // Fecha o JSON final
    strings.write_string(&final_body_buf, "}")
    
    body := strings.to_string(final_body_buf)
    // Nota: Aqui não precisamos de delete(body) pois o builder foi destruído mas strings.to_string retorna um pedaço do buffer interno do builder se for usado dessa forma. 
    // Corrigido para garantir que o body seja uma string clonada antes da destruição do builder:
    final_payload := strings.clone(body)
    defer delete(final_payload)

    if write_err := os.write_entire_file("compat_req.json", transmute([]byte)final_payload); write_err != 0 {
        fmt.println("[Compat Error] Falha ao escrever compat_req.json:", write_err)
        return {}, false
    }
    defer os.remove("compat_req.json")

    auth_header := strings.concatenate({"Authorization: Bearer ", s.api_key})
    defer delete(auth_header)

    fmt.printf("[Compat Provider] Solicitando completamento em %s (%s)...\n", s.api_base, s.model)

    // Monta o comando curl com headers base
    cmd := make([dynamic]string, context.allocator)
    defer delete(cmd)
    
    append(&cmd, "curl", "-s", "-X", "POST", s.api_base)
    append(&cmd, "-H", "Content-Type: application/json")
    append(&cmd, "-H", auth_header)
    
    // Injeta headers específicos se for OpenRouter
    if strings.contains(s.api_base, "openrouter.ai") {
        append(&cmd, "-H", "HTTP-Referer: https://github.com/micelio/agnt")
        append(&cmd, "-H", "X-Title: Agnt (Odin)")
    }
    
    append(&cmd, "-d", "@compat_req.json")

    desc := os.Process_Desc {
        command = cmd[:],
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
        if len(stderr) > 0 {
            fmt.printf("Stderr: %s\n", string(stderr))
        }
        return {}, false
    }

    resp_data: Completion_Response
    unmarshal_err := json.unmarshal(stdout, &resp_data)
    if unmarshal_err != nil {
        fmt.println("[Compat Error] Falha ao parsear JSON:", unmarshal_err)
        return {}, false
    }

    if len(resp_data.choices) == 0 {
        fmt.println("[Compat Error] Resposta sem choices")
        return {}, false
    }

    fmt.println("[Compat Provider] Resposta recebida com sucesso.")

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
