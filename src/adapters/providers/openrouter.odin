package providers

import "../../agnt_types"
import "../../agnt_ports"
import "core:fmt"
import "core:time"
import "core:os"
import "core:encoding/json"
import "core:strings"

OpenRouter_Provider :: struct {
    api_key:  string,
    api_base: string,
    model:    string,
}

openrouter_complete :: proc(self: rawptr, session: ^agnt_types.Session) -> (agnt_types.Message, bool) {
    s := cast(^OpenRouter_Provider)self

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
        case .Tool:       role_str = "tool"
        }
        append(&req_json.messages, Message_JSON{role = role_str, content = msg.content})
    }

    body, _ := json.marshal(req_json)
    defer delete(body)

    // Escreve o corpo em um arquivo temporário para o curl
    if write_err := os.write_entire_file("openrouter_req.json", body); write_err != 0 {
        fmt.println("[OpenRouter Error] Falha ao escrever openrouter_req.json:", write_err)
        return {}, false
    }
    defer os.remove("openrouter_req.json")

    auth_header := strings.concatenate({"Authorization: Bearer ", s.api_key})
    defer delete(auth_header)

    fmt.printf("[OpenRouter] Solicitando completamento (%s)...\n", s.model)

    desc := os.Process_Desc {
        command = []string {
            "curl", "-s", "-X", "POST", s.api_base,
            "-H", "Content-Type: application/json",
            "-H", "HTTP-Referer: https://github.com/micelio/agnt", // Opcional para OpenRouter
            "-H", "X-Title: Agnt (Odin)",                         // Opcional para OpenRouter
            "-H", auth_header,
            "-d", "@openrouter_req.json",
        },
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil {
        fmt.println("[OpenRouter Error] Falha ao executar curl:", err)
        return {}, false
    }
    defer delete(stdout)
    defer delete(stderr)

    if state.exit_code != 0 {
        fmt.println("[OpenRouter Error] Curl falhou com código:", state.exit_code)
        if len(stderr) > 0 {
            fmt.printf("Stderr: %s\n", string(stderr))
        }
        return {}, false
    }

    resp_data: Completion_Response
    unmarshal_err := json.unmarshal(stdout, &resp_data)
    if unmarshal_err != nil {
        fmt.println("[OpenRouter Error] Falha ao parsear JSON:", unmarshal_err)
        return {}, false
    }

    if len(resp_data.choices) == 0 {
        fmt.println("[OpenRouter Error] Resposta sem choices")
        return {}, false
    }

    fmt.println("[OpenRouter] Resposta recebida com sucesso.")

    reply := agnt_types.Message {
        role = .Assistant,
        content = strings.clone(resp_data.choices[0].message.content),
        timestamp = time.now(),
    }

    return reply, true
}

make_openrouter_provider :: proc(api_key: string, model: string = "openai/gpt-3.5-turbo") -> agnt_ports.Provider {
    data := new(OpenRouter_Provider)
    data.api_key = api_key
    data.api_base = "https://openrouter.ai/api/v1/chat/completions"
    data.model = model
    
    return agnt_ports.Provider {
        data = data,
        complete = openrouter_complete,
    }
}
