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

compatible_complete :: proc(self: rawptr, session: ^agnt_types.Session, tools: []agnt_ports.Tool, extra_system: []agnt_types.Message) -> (agnt_types.Message, bool) {
    s := cast(^Compatible_Provider)self

    req_json: Request_JSON
    req_json.model = s.model
    req_json.messages = make([dynamic]Message_JSON)
    defer delete(req_json.messages)
    
    // 1. Injeta mensagens de sistema extras no início
    for msg in extra_system {
        m_json := Message_JSON {
            role = "system",
            content = msg.content,
        }
        append(&req_json.messages, m_json)
    }

    // 2. Adiciona Tools à requisição se existirem (como strings placeholder)
    if len(tools) > 0 {
        req_json.tool_choice = "auto"
        req_json.tools = make([dynamic]Tool_Spec_JSON)
        defer delete(req_json.tools)

        for t in tools {
            append(&req_json.tools, Tool_Spec_JSON{
                type = "function",
                function = {
                    name = t.name,
                    description = t.description,
                    parameters = "__AGNT_PARAMS_PLACEHOLDER__",
                },
            })
        }
    }

    // 3. Adiciona o histórico da sessão
    for msg in session.messages {
        role_str: string
        switch msg.role {
        case .System:    role_str = "system"
        case .User:      role_str = "user"
        case .Assistant: role_str = "assistant"
        case .Tool:      role_str = "tool"
        }
        
        m_json := Message_JSON {
            role = role_str, 
            tool_call_id = msg.tool_call_id,
        }
        
        if len(msg.tool_calls) > 0 {
            m_json.tool_calls = msg.tool_calls[:]
            m_json.content = json.Null{}
        } else {
            m_json.content = msg.content
        }
        
        append(&req_json.messages, m_json)
    }

    body_base, marshal_err := json.marshal(req_json)
    if marshal_err != nil {
        fmt.println("[Compat Error] Falha ao serializar requisição JSON base:", marshal_err)
        return {}, false
    }
    defer delete(body_base)

    // 4. Substituição manual dos placeholders de parâmetros pelo JSON bruto
    // Isso evita o uso de json.Value que causa SEGV no marshal do Odin
    final_payload := string(body_base)
    for t in tools {
        placeholder := `"parameters":"__AGNT_PARAMS_PLACEHOLDER__"`
        target := fmt.tprintf(`"parameters":%s`, t.parameters_json)
        
        new_payload, _ := strings.replace(final_payload, placeholder, target, 1, context.allocator)
        if final_payload != string(body_base) do delete(final_payload)
        final_payload = new_payload
    }
    defer if final_payload != string(body_base) do delete(final_payload)

    if write_err := os.write_entire_file("compat_req.json", transmute([]byte)final_payload); write_err != 0 {
        fmt.println("[Compat Error] Falha ao escrever compat_req.json:", write_err)
        return {}, false
    }
    defer os.remove("compat_req.json")

    auth_header := strings.concatenate({"Authorization: Bearer ", s.api_key})
    defer delete(auth_header)

    fmt.printf("[Compat Provider] Solicitando completamento em %s (%s)...\n", s.api_base, s.model)

    cmd := make([dynamic]string, context.allocator)
    defer delete(cmd)
    
    append(&cmd, "curl", "-s", "-X", "POST", s.api_base)
    append(&cmd, "-H", "Content-Type: application/json")
    append(&cmd, "-H", auth_header)
    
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
        fmt.printf("[Debug Raw] %s\n", string(stdout))
        return {}, false
    }

    if len(resp_data.choices) == 0 {
        fmt.println("[Compat Error] Resposta sem choices")
        fmt.printf("[Debug Raw] %s\n", string(stdout))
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
