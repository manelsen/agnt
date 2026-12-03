package agnt_types

import "core:time"

Role :: enum {
    System,
    User,
    Assistant,
    Tool,
}

Message :: struct {
    role:         Role,
    content:      string,
    id:           string,
    timestamp:    time.Time,
    
    // Suporte a Tools (OpenAI Standard)
    tool_calls:   [dynamic]Tool_Call,
    tool_call_id: string,
}

Tool_Function_Call :: struct {
    name:      string `json:"name"`,
    arguments: string `json:"arguments"`, // JSON string
}

Tool_Call :: struct {
    id:        string `json:"id"`,
    type:      string `json:"type"`, // Sempre "function" por enquanto
    function:  Tool_Function_Call `json:"function"`,
}

Session :: struct {
    id:       string,
    messages: [dynamic]Message,
    metadata: map[string]string,
}

// Libera todas as strings e tool calls pertencentes a uma `Message`.
message_destroy :: proc(msg: ^Message) {
    if len(msg.content) > 0 do delete(msg.content)
    if len(msg.id) > 0 do delete(msg.id)
    if len(msg.tool_call_id) > 0 do delete(msg.tool_call_id)
    for tc in msg.tool_calls {
        if len(tc.id) > 0 do delete(tc.id)
        if len(tc.type) > 0 do delete(tc.type)
        if len(tc.function.name) > 0 do delete(tc.function.name)
        if len(tc.function.arguments) > 0 do delete(tc.function.arguments)
    }
    delete(msg.tool_calls)
    msg^ = {}
}

// Libera o `session.metadata` e as strings que ele guardou. `Session` é dona do
// mapa; quem constrói a sessão não precisa decompor a ordem.
session_metadata_destroy :: proc(s: ^Session) {
    for key, value in s.metadata {
        if len(key) > 0 do delete(key)
        if len(value) > 0 do delete(value)
    }
    delete(s.metadata)
    s.metadata = nil
}
