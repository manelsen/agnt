package main

import "core:fmt"
import "core:os"
import "core:strings"
import "agnt_types"
import "agnt_core" 
import "agnt_ports"
import "config"
import "adapters/channels"
import "adapters/providers"

main :: proc() {
    fmt.println("--- 🔨 Agnt v0.1 (Odin) ---")

    // Inicializa carregamento do .env global
    config.init()

    // Lógica de argumentos CLI
    args := os.args
    if len(args) > 1 && args[1] == "--setup" {
        config.interactive_setup()
        os.exit(0)
    }

    api_key, ok := config.get_env("ZAI_API_KEY")
    if !ok {
        fmt.println("[Aviso] ZAI_API_KEY não configurada em ~/.agnt/config/.env")
        fmt.print("Deseja configurar agora? (s/N): ")
        buf: [16]byte
        n, _ := os.read(os.stdin, buf[:])
        res := strings.trim_space(string(buf[:n]))
        if strings.to_lower(res) == "s" {
            config.interactive_setup()
            api_key, ok = config.get_env("ZAI_API_KEY")
        } else {
            fmt.println("[Erro] Não é possível prosseguir sem API_KEY.")
            os.exit(1)
        }
    }

    session := agnt_types.Session {
        id = "default-cli-session",
        messages = make([dynamic]agnt_types.Message),
        metadata = make(map[string]string),
    }

    // Seleção de canal (CLI por padrão, Telegram se token for provido)
    channel: agnt_ports.Channel
    telegram_token, tg_ok := config.get_env("TELEGRAM_TOKEN")
    if tg_ok {
        fmt.println("[Init] Usando Telegram Channel.")
        channel = channels.make_telegram_channel(telegram_token)
    } else {
        fmt.println("[Init] Usando CLI Channel.")
        channel = channels.make_cli_channel("Agnt> ")
    }

    // Seleção de Provider (Unificado: Tudo agora é OpenAI Compatible)
    provider: agnt_ports.Provider
    compat_base, compat_base_ok := config.get_env("OPENAI_COMPATIBLE_API_BASE")
    compat_key, compat_key_ok := config.get_env("OPENAI_COMPATIBLE_API_KEY")

    if !compat_base_ok {
        fmt.println("[Erro] Nenhum provedor configurado. Rode ./agnt --setup")
        os.exit(1)
    }

    // Obtém modelo do .env ou usa o padrão correto
    model, model_ok := config.get_env("DEFAULT_MODEL")
    if !model_ok {
        if strings.contains(compat_base, "openrouter.ai") do model = "openrouter/free"
        else if strings.contains(compat_base, "z.ai") do model = "glm-4.7"
        else do model = "custom-model"
    }

    if !compat_key_ok do compat_key = ""
    
    fmt.printf("[Init] Usando Provedor em %s (Modelo: %s).\n", compat_base, model)
    provider = providers.make_compatible_provider(compat_base, compat_key, model)

    // Inicialização da Memória
    workspace := config.get_workspace_path()
    memory := agnt_core.memory_init(workspace)
    defer agnt_core.memory_deinit(&memory)
    
    // Bootstrap inicial a partir de .md
    is_first_run := agnt_core.bootstrap_memory(&memory)

    agnt := agnt_core.Agent {
        session  = &session,
        channel  = channel,
        provider = provider,
        memory   = &memory,
        is_first_run = is_first_run,
    }

    fmt.println("[Init] Agente pronto. Digite algo para começar.")

    agnt_core.agent_loop(&agnt)
}
