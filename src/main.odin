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
import "adapters/tools"

main :: proc() {
    fmt.println("--- 🔨 Agnt v0.1 (Odin) ---")

    // Inicializa carregamento do .env global
    config.init()

    // Lógica de argumentos CLI
    args := os.args
    if len(args) > 1 {
        switch args[1] {
        case "--setup":
            config.interactive_setup()
            os.exit(0)
        case "service":
            agnt_core.handle_service_command(args[1:])
            os.exit(0)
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

    // Inicialização da Memória (MD + SQLite)
    workspace := config.get_workspace_path()
    memory := agnt_core.memory_init(workspace)
    defer agnt_core.memory_deinit(&memory)
    
    persistent_mem, db_ok := agnt_core.memory_db_init(workspace)
    if db_ok {
        defer agnt_core.memory_db_close(persistent_mem)
    }

    // Bootstrap inicial a partir de .md
    is_first_run := agnt_core.bootstrap_memory(&memory)

    // Ferramentas (Tools)
    workspace_tools := tools.make_workspace_tools(workspace)
    defer delete(workspace_tools)
    
    web_tools := tools.make_web_tools(workspace)
    defer delete(web_tools)

    mem_tools := tools.make_memory_tools(persistent_mem)
    defer delete(mem_tools)

    // Junta todas as ferramentas
    all_tools := make([dynamic]agnt_ports.Tool)
    defer delete(all_tools)
    for t in workspace_tools do append(&all_tools, t)
    for t in web_tools       do append(&all_tools, t)
    for t in mem_tools       do append(&all_tools, t)

    agnt := agnt_core.Agent {
        session           = &session,
        channel           = channel,
        provider          = provider,
        memory            = &memory,
        persistent_memory = persistent_mem,
        tools             = all_tools,
        is_first_run      = is_first_run,
    }

    fmt.println("[Init] Agente pronto. Digite algo para começar.")

    agnt_core.agent_loop(&agnt)
}
