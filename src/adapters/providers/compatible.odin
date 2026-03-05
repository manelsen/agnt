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

compatible_complete :: proc(self: rawptr, session: ^agnt_types.Session) -> (agnt_types.Message, bool) {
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
        append(&req_json.messages, Message_JSON{role = role_str, content = msg.content})
    }

    body, _ := json.marshal(req_json)
    defer delete(body)

    if write_err := os.write_entire_file("compat_req.json", body); write_err != 0 {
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

    reply := agnt_types.Message {
        role = .Assistant,
        content = strings.clone(resp_data.choices[0].message.content),
        timestamp = time.now(),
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
