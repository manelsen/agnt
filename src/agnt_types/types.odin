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

Tool_Call :: struct {
    id:        string,
    type:      string, // Sempre "function" por enquanto
    function: struct {
        name:      string,
        arguments: string, // JSON string
    },
}

Session :: struct {
    id:       string,
    messages: [dynamic]Message,
    metadata: map[string]string,
}
