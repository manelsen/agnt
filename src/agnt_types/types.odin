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
