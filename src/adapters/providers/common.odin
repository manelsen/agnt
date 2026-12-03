package providers

import "../../agnt_types"
import "core:os"
import "core:fmt"
import "core:encoding/json"
import "core:strings"
import "core:time"
import "core:strconv"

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
    // Imediatamente depois da chamada: o caminho de erro também alocou os
    // buffers de stdout/stderr.
    defer delete(stdout)
    defer delete(stderr)
    if err != nil || state.exit_code != 0 {
        return models
    }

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
    defer {
        for &m in resp.data {
            if len(m.id) > 0 do delete(m.id)
            if len(m.name) > 0 do delete(m.name)
            if len(m.pricing.prompt) > 0 do delete(m.pricing.prompt)
        }
        delete(resp.data)
    }
    if unmarshal_err := json.unmarshal(stdout, &resp); unmarshal_err != nil {
        discovery_json_error_destroy(unmarshal_err)
    } else {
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
    defer delete(stdout)
    defer delete(stderr)
    if err != nil || state.exit_code != 0 {
        return models
    }

    JSON_Data :: struct {
        data: []struct {
            id: string,
        },
    }

    resp: JSON_Data
    defer {
        for &m in resp.data {
            if len(m.id) > 0 do delete(m.id)
        }
        delete(resp.data)
    }
    if unmarshal_err := json.unmarshal(stdout, &resp); unmarshal_err != nil {
        discovery_json_error_destroy(unmarshal_err)
    } else {
        for m in resp.data {
            append(&models, Provider_Model_Info{
                id   = strings.clone(m.id),
                name = strings.clone(m.id),
            })
        }
    }

    return models
}

// --- Política de retry ---
//
// Provedores de LLM falham de forma transitória com frequência: 429 de rate
// limit, 502 de gateway, timeout de rede. Antes disso, qualquer uma dessas
// derrubava o turno inteiro — o usuário perdia a mensagem e tinha de repetir.
//
// A regra: só retenta o que é transitório. 401/403/400 são erro de configuração
// ou de payload; insistir só gasta tempo e polui o log.

Retry_Policy :: struct {
    max_attempts: int,           // total, incluindo a primeira
    base_delay:   time.Duration, // 1 s
    max_delay:    time.Duration, // 30 s
}

DEFAULT_RETRY_POLICY :: Retry_Policy {
    max_attempts = 3,
    base_delay   = time.Second,
    max_delay    = 30 * time.Second,
}

// Decide se vale tentar de novo e quanto esperar.
// `retry_after` > 0 (cabeçalho `Retry-After`, quando houver) tem precedência.
classify_retryable :: proc(http_status: int, curl_exit: int) -> (retry: bool) {
    switch curl_exit {
    case 6, 7, 28, 35, 52, 56: // DNS, conexão, timeout, TLS, resposta vazia, recv
        return true
    case 0:
        // Erro de HTTP.
        return http_status == 408 || http_status == 425 || http_status == 429 || http_status >= 500
    }
    return false
}

// Backoff exponencial com teto. `attempt` é 1 para a primeira repetição.
// O jitter evita que vários agentes batam no provedor no mesmo instante.
retry_delay :: proc(policy: Retry_Policy, attempt_in: int, jitter_seed: u64) -> time.Duration {
    attempt := attempt_in
    if attempt < 1 do attempt = 1
    d := policy.base_delay
    for _ in 1..<attempt {
        d *= 2
        if d >= policy.max_delay do break
    }
    if d > policy.max_delay do d = policy.max_delay

    // ±25% determinístico: o seed vem do relógio, não de estado global.
    spread := u64(d) / 4
    if spread > 0 {
        offset := i64(jitter_seed % (spread * 2 + 1)) - i64(spread)
        d = time.Duration(i64(d) + offset)
    }
    return d
}

// Intervalo pedido pelo servidor em `Retry-After` (só a forma em segundos).
parse_retry_after :: proc(headers_raw: string) -> time.Duration {
    // `curl -D` seria mais correto, mas o provider não captura headers hoje;
    // esta função existe para quando isso mudar e já fica testada.
    rem := headers_raw
    for line in strings.split_lines_iterator(&rem) {
        lower := strings.to_lower(line)
        defer delete(lower)
        if !strings.has_prefix(lower, "retry-after:") do continue
        value := strings.trim_space(line[len("retry-after:"):])
        if secs, ok := strconv.parse_int(value); ok && secs > 0 {
            return time.Duration(secs) * time.Second
        }
    }
    return 0
}

// O erro de campo do `encoding/json` carrega `field` alocado pelo parser. A
// descoberta só consulta o JSON, então libera o erro no mesmo lugar.
discovery_json_error_destroy :: proc(err: json.Unmarshal_Error) {
    #partial switch e in err {
    case json.Unsupported_Type_Error:
        if raw_data(e.field) != nil do delete(e.field)
    case json.Unknown_Field_Error:
        if raw_data(e.field) != nil do delete(e.field)
    }
}
