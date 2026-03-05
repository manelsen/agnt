package providers

import "../../agnt_types"
import "../../agnt_ports"
import "core:fmt"
import "core:time"
import "core:os"
import "core:encoding/json"
import "core:strings"

Z_AI_Provider :: struct {
    api_key:  string,
    api_base: string,
    model:    string,
}

Message_JSON :: struct {
    role:    string,
    content: string,
}

Completion_Request :: struct {
    model:    string,
    messages: [dynamic]Message_JSON,
}

Completion_Response :: struct {
    choices: []struct {
        message: struct {
            content: string,
        },
    },
}

z_ai_complete :: proc(self: rawptr, session: ^agnt_types.Session) -> (agnt_types.Message, bool) {
    s := cast(^Z_AI_Provider)self
    
    req_json := Completion_Request {
        model = s.model,
        messages = make([dynamic]Message_JSON),
    }
    defer delete(req_json.messages)

    for msg in session.messages {
        role_str: string
        switch msg.role {
        case .System:    role_str = "system"
        case .User:      role_str = "user"
        case .Assistant: role_str = "assistant"
        case .Tool:      role_str = "tool"
        }
        append(&req_json.messages, Message_JSON{role_str, msg.content})
    }

    body, _ := json.marshal(req_json)
    defer delete(body)

    if write_err := os.write_entire_file("agnt_req.json", body); write_err != 0 {
        fmt.println("[Z.AI Error] Falha ao escrever agnt_req.json:", write_err)
        return {}, false
    }
    defer os.remove("agnt_req.json")

    auth_header := strings.concatenate({"Authorization: Bearer ", s.api_key})
    defer delete(auth_header)

    fmt.printf("[Z-AI] Solicitando completamento com modelo: %s\n", s.model)

    desc := os.Process_Desc {
        command = []string {
            "curl", "-s", "-X", "POST", s.api_base,
            "-H", "Content-Type: application/json",
            "-H", auth_header,
            "-d", "@agnt_req.json",
        },
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil {
        fmt.println("[Z-AI Error] Falha ao executar processo curl:", err)
        return {}, false
    }
    defer delete(stdout)
    defer delete(stderr)

    if state.exit_code != 0 {
        fmt.println("[Z-AI Error] Curl falhou com código:", state.exit_code)
        if len(stderr) > 0 {
            fmt.printf("Stderr: %s\n", string(stderr))
        }
        return {}, false
    }

    resp_data: Completion_Response
    unmarshal_err := json.unmarshal(stdout, &resp_data)
    if unmarshal_err != nil {
        fmt.println("[Z-AI Error] Falha ao parsear JSON:", unmarshal_err)
        // fmt.printf("Stdout: %s\n", string(stdout))
        return {}, false
    }

    if len(resp_data.choices) == 0 {
        fmt.println("[Z-AI Error] Resposta sem choices")
        return {}, false
    }

    fmt.println("[Z-AI] Resposta recebida com sucesso.")

    reply := agnt_types.Message {
        role = .Assistant,
        content = strings.clone(resp_data.choices[0].message.content),
        timestamp = time.now(),
    }
    
    return reply, true
}

make_z_ai_provider :: proc(api_key: string, model: string = "glm-4.7") -> agnt_ports.Provider {
    data := new(Z_AI_Provider)
    data.api_key = api_key
    data.api_base = "https://api.z.ai/api/coding/paas/v4/chat/completions"
    data.model = model
    
    return agnt_ports.Provider {
        data = data,
        complete = z_ai_complete,
    }
}
