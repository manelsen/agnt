package providers

// Estruturas comuns para providers que usam o padrão OpenAI/ChatCompletions
Completion_Response :: struct {
    choices: []struct {
        message: struct {
            content: string,
        },
    },
}

Message_JSON :: struct {
    role:    string,
    content: string,
}

Request_JSON :: struct {
    model:    string,
    messages: [dynamic]Message_JSON,
}
