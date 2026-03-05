package main

import "core:fmt"
import "core:os"
import "agnt_types"
import "agnt_core" 
import "agnt_ports"
import "config"
import "adapters/channels"
import "adapters/providers"

main :: proc() {
    fmt.println("--- 🔨 Agnt v0.1 (Odin) ---")

    // Inicializa carregamento do .env
    config.init()

    api_key, ok := config.get_env("ZAI_API_KEY")
    if !ok {
        fmt.println("[Erro] Variável de ambiente ZAI_API_KEY não encontrada.")
        os.exit(1)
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

    z_ai_provider := providers.make_z_ai_provider(api_key, "glm-4.7")

    // Inicialização da Memória
    memory := agnt_core.memory_init()
    defer agnt_core.memory_deinit(&memory)
    
    // Bootstrap inicial a partir de .md
    is_first_run := agnt_core.bootstrap_memory(&memory)

    agnt := agnt_core.Agent {
        session  = &session,
        channel  = channel,
        provider = z_ai_provider,
        memory   = &memory,
        is_first_run = is_first_run,
    }

    fmt.println("[Init] Agente pronto. Digite algo para começar.")

    agnt_core.agent_loop(&agnt)
}
