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
    role:    string,
    content: string,
}

Request_JSON :: struct {
    model:       string,
    messages:    [dynamic]Message_JSON,
    // Removido tools daqui para build manual e seguro do JSON final
    tool_choice: string,
}

Tool_Spec_JSON :: struct {
    type:     string,
    function: Tool_Function_JSON,
}

Tool_Function_JSON :: struct {
    name:        string,
    description: string,
    parameters:  json.Value,
}

// Lista de provedores conhecidos para facilitar o setup
Compat_Provider_Info :: struct {
    name:    string,
    display: string,
    url:     string,
}

known_providers := []Compat_Provider_Info{
    { "groq",       "Groq (Ultra Rápido!)", "https://api.groq.com/openai/v1/chat/completions" },
    { "mistral",    "Mistral AI",           "https://api.mistral.ai/v1/chat/completions" },
    { "deepseek",   "DeepSeek",             "https://api.deepseek.com/chat/completions" },
    { "together",   "Together AI",          "https://api.together.xyz/v1/chat/completions" },
    { "fireworks",  "Fireworks AI",         "https://api.fireworks.ai/inference/v1/chat/completions" },
    { "openrouter", "OpenRouter",           "https://openrouter.ai/api/v1/chat/completions" },
    { "lmstudio",   "LM Studio (Local)",    "http://localhost:1234/v1/chat/completions" },
    { "ollama",     "Ollama (Local)",       "http://localhost:11434/v1/chat/completions" },
    { "zai",        "Z-AI",                 "https://api.z.ai/api/coding/paas/v4/chat/completions" },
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

// Busca modelos no Groq (Exige API Key)
fetch_groq_models :: proc(api_key: string) -> [dynamic]Provider_Model_Info {
    models := make([dynamic]Provider_Model_Info)

    auth_header := strings.concatenate({"Authorization: Bearer ", api_key})
    defer delete(auth_header)

    desc := os.Process_Desc {
        command = []string{
            "curl", "-s", "https://api.groq.com/openai/v1/models",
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
                name = strings.clone(m.id), // Groq não tem campo 'name' separado
            })
        }
    }

    return models
}
