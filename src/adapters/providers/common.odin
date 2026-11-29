package providers

import "../../agnt_types"
import "core:os"
import "core:fmt"
import "core:encoding/json"
import "core:strings"

// Estruturas comuns para providers que usam o padrão OpenAI/ChatCompletions
Completion_Response :: struct {
    choices: []struct {
        message: struct {
            role:       string,
            content:    string,
            tool_calls: []agnt_types.Tool_Call,
        },
    },
}

Message_JSON :: struct {
    role:         string `json:"role"`,
    content:      json.Value `json:"content"`,
    tool_call_id: string `json:"tool_call_id,omitempty"`,
    tool_calls:   []agnt_types.Tool_Call `json:"tool_calls,omitempty"`,
}

Request_JSON :: struct {
    model:       string `json:"model"`,
    messages:    [dynamic]Message_JSON `json:"messages"`,
    tools:       [dynamic]Tool_Spec_JSON `json:"tools,omitempty"`,
    tool_choice: string `json:"tool_choice,omitempty"`,
}

Tool_Spec_JSON :: struct {
    type:     string `json:"type"`,
    function: Tool_Function_JSON `json:"function"`,
}

Tool_Function_JSON :: struct {
    name:        string `json:"name"`,
    description: string `json:"description"`,
    parameters:  string `json:"parameters"`, // Placeholder para substituição manual
}

// Lista de provedores conhecidos para facilitar o setup
Compat_Provider_Info :: struct {
    name:          string,
    display:       string,
    url:           string,
    default_model: string,
}

known_providers := []Compat_Provider_Info{
    { "groq",       "Groq (Ultra Rápido!)", "https://api.groq.com/openai/v1/chat/completions", "llama-3.3-70b-versatile" },
    { "mistral",    "Mistral AI",           "https://api.mistral.ai/v1/chat/completions",           "mistral-large-latest" },
    { "deepseek",   "DeepSeek",             "https://api.deepseek.com/chat/completions",             "deepseek-chat" },
    { "together",   "Together AI",          "https://api.together.xyz/v1/chat/completions",          "meta-llama/Llama-3.3-70B-Instruct-Turbo" },
    { "fireworks",  "Fireworks AI",         "https://api.fireworks.ai/inference/v1/chat/completions", "accounts/fireworks/models/llama-v3p3-70b-instruct" },
    { "openrouter", "OpenRouter",           "https://openrouter.ai/api/v1/chat/completions",           "openrouter/free" },
    { "opencode",   "Opencode Zen",         "https://opencode.ai/zen/v1/chat/completions",             "gpt-4o-mini" },
    { "lmstudio",   "LM Studio (Local)",    "http://localhost:1234/v1/chat/completions",            "local-model" },
    { "ollama",     "Ollama (Local)",       "http://localhost:11434/v1/chat/completions",           "llama3" },
    { "zai",        "Z-AI",                 "https://api.z.ai/api/coding/paas/v4/chat/completions",   "glm-4.7" },
}

Provider_Model_Info :: struct {
    id:   string,
    name: string,
}

// Busca modelos no OpenRouter (API Pública)
fetch_openrouter_free_models :: proc() -> [dynamic]Provider_Model_Info {
    models := make([dynamic]Provider_Model_Info)

    desc := os.Process_Desc {
        command = []string{"curl", "-s", "https://openrouter.ai/api/v1/models"},
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil || state.exit_code != 0 {
        return models
    }
    defer delete(stdout)
    defer delete(stderr)

    JSON_Data :: struct {
        data: []struct {
            id:      string,
            name:    string,
            pricing: struct {
                prompt: string,
            },
        },
    }

    resp: JSON_Data
    if json.unmarshal(stdout, &resp) == nil {
        for m in resp.data {
            if m.pricing.prompt == "0" {
                append(&models, Provider_Model_Info{
                    id   = strings.clone(m.id),
                    name = strings.clone(m.name),
                })
            }
        }
    }

    return models
}

// Deriva o endpoint de listagem de modelos a partir da base de chat.
// O resultado pertence ao chamador.
models_url_for :: proc(api_base: string, allocator := context.allocator) -> string {
    base := api_base
    if strings.has_suffix(base, "/chat/completions") {
        base = base[:len(base) - len("/chat/completions")]
    }

    // Um único buffer, liberado no fim: concatenar direto no `api_base`
    // vazava a cada chamada.
    url_buf := strings.builder_make(allocator)
    defer strings.builder_destroy(&url_buf)
    strings.write_string(&url_buf, base)
    if !strings.has_suffix(base, "/models") {
        if !strings.has_suffix(base, "/") do strings.write_byte(&url_buf, '/')
        strings.write_string(&url_buf, "models")
    }
    return strings.clone(strings.to_string(url_buf), allocator)
}

// Busca modelos em qualquer provedor compatível com OpenAI
fetch_generic_models :: proc(api_base: string, api_key: string) -> [dynamic]Provider_Model_Info {
    models := make([dynamic]Provider_Model_Info)

    models_url := models_url_for(api_base)
    defer delete(models_url)

    fmt.printf("[Discovery] Buscando modelos em: %s\n", models_url)

    auth_header := strings.concatenate({"Authorization: Bearer ", api_key})
    defer delete(auth_header)

    desc := os.Process_Desc {
        command = []string{
            "curl", "-s", models_url,
            "-H", auth_header,
        },
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil || state.exit_code != 0 {
        return models
    }
    defer delete(stdout)
    defer delete(stderr)

    JSON_Data :: struct {
        data: []struct {
            id: string,
        },
    }

    resp: JSON_Data
    if json.unmarshal(stdout, &resp) == nil {
        for m in resp.data {
            append(&models, Provider_Model_Info{
                id   = strings.clone(m.id),
                name = strings.clone(m.id),
            })
        }
    }

    return models
}
