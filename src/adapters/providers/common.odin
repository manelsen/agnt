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

// Lista de provedores conhecidos para facilitar o setup
Compat_Provider_Info :: struct {
    name:    string,
    display: string,
    url:     string,
}

known_providers := []Compat_Provider_Info{
    { "groq",       "Groq (Rápido!)",      "https://api.groq.com/openai/v1/chat/completions" },
    { "mistral",    "Mistral AI",          "https://api.mistral.ai/v1/chat/completions" },
    { "deepseek",   "DeepSeek",            "https://api.deepseek.com/chat/completions" },
    { "together",   "Together AI",         "https://api.together.xyz/v1/chat/completions" },
    { "fireworks",  "Fireworks AI",        "https://api.fireworks.ai/inference/v1/chat/completions" },
    { "openrouter", "OpenRouter",          "https://openrouter.ai/api/v1/chat/completions" },
    { "lmstudio",   "LM Studio (Local)",   "http://localhost:1234/v1/chat/completions" },
    { "ollama",     "Ollama (Local)",      "http://localhost:11434/v1/chat/completions" },
    { "zai",        "Z-AI",                "https://api.z.ai/api/coding/paas/v4/chat/completions" },
}
