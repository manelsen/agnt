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
import mcp "adapters/mcp"

// Sobe os servidores MCP configurados e coleta as ferramentas de cada um.
// Falha em um servidor não impede o agente de iniciar.
start_mcp_servers :: proc() -> ([dynamic]^mcp.Server, mcp.Server_Config_Set) {
    servers := make([dynamic]^mcp.Server)
    mcp.ignore_sigpipe()

    path := mcp.default_config_path()
    defer delete(path)

    configs, ok := mcp.load_config(path)
    if !ok do return servers, {}

    for cfg in configs.servers {
        server: ^mcp.Server
        started: bool

        if len(cfg.url) > 0 {
            fmt.printf("[MCP] Conectando em '%s' (HTTP %s)...\n", cfg.name, cfg.url)
            server, started = mcp.server_start_http(cfg.name, cfg.url, mcp.Http_Options {
                bearer        = cfg.bearer,
                oauth         = cfg.oauth,
                client_id     = cfg.oauth_client_id,
                client_secret = cfg.oauth_client_secret,
            })
        } else {
            fmt.printf("[MCP] Conectando em '%s' (%s)...\n", cfg.name, cfg.command[0])
            server, started = mcp.server_start(cfg.name, cfg.command)
        }
        if !started {
            fmt.printf("[MCP] Falha ao conectar em '%s'; seguindo sem ele.\n", cfg.name)
            continue
        }
        if !mcp.server_list_tools(server) {
            fmt.printf("[MCP] Servidor '%s' não listou ferramentas: %s\n", cfg.name, mcp.server_last_error(server))
            mcp.server_destroy(server)
            continue
        }
        fmt.printf("[MCP] '%s' expôs %d ferramenta(s).\n", cfg.name, len(server.tools))
        append(&servers, server)
    }

    return servers, configs
}

stop_mcp_servers :: proc(servers: [dynamic]^mcp.Server) {
    for server in servers {
        mcp.server_destroy(server)
    }
    delete(servers)
}

main :: proc() {
    fmt.println("--- 🔨 Agnt v0.1 (Odin) ---")

    // Inicializa carregamento do .env global
    config.init()

    // Lógica de argumentos CLI
    args := os.args
    if len(args) > 1 {
        switch args[1] {
        case "--version", "-v":
            fmt.println("agnt 0.1")
            os.exit(0)
        case "--help", "-h":
            fmt.println(`Uso: agnt [comando]

Comandos:
  (nenhum)        Inicia o agente (canal CLI, ou Telegram se TELEGRAM_TOKEN estiver configurado)
  --setup         Configuração interativa (provedor, chave, modelo, Telegram)
  service <cmd>   Gerencia o serviço systemd do usuário
                  (install | uninstall | start | stop | restart | status)
  --version, -v   Mostra a versão
  --help, -h      Mostra esta ajuda

Durante a sessão:
  /help           Lista os comandos disponíveis
  /memory         Mostra os fatos e relações guardados no SQLite
  /bootstrap      Reativa o modo de configuração de identidade
  /exit           Encerra o agente

Configuração: ~/.agnt/config/.env
Workspace:    ~/.agnt/workspace`)
            os.exit(0)
        case "--setup":
            config.interactive_setup()
            os.exit(0)
        case "service":
            agnt_core.handle_service_command(args[1:])
            os.exit(0)
        }
    }

    // Aloca Session no Heap
    session := new(agnt_types.Session)
    session.id = "default-cli-session"
    session.messages = make([dynamic]agnt_types.Message)
    session.metadata = make(map[string]string)

    // Seleção de canal (CLI por padrão, Telegram se token for provido)
    channel: agnt_ports.Channel
    telegram_token, tg_ok := config.get_env("TELEGRAM_TOKEN")
    if tg_ok {
        fmt.println("[Init] Usando Telegram Channel.")
        tg_api_base, tg_base_ok := config.get_env("TELEGRAM_API_BASE")
        channel = channels.make_telegram_channel(telegram_token, tg_base_ok ? tg_api_base : "")
    } else {
        fmt.println("[Init] Usando CLI Channel.")
        channel = channels.make_cli_channel("Agnt> ")
    }

    // Seleção de Provider
    compat_base, compat_base_ok := config.get_env("OPENAI_COMPATIBLE_API_BASE")
    compat_key, compat_key_ok := config.get_env("OPENAI_COMPATIBLE_API_KEY")

    if !compat_base_ok {
        fmt.println("[Erro] Nenhum provedor configurado. Rode ./agnt --setup")
        os.exit(1)
    }
// Obtém modelo do .env ou usa o padrão correto
model, model_ok := config.get_env("DEFAULT_MODEL")

// Auto-correção para Groq: se o modelo tem '/' mas o endpoint é Groq, ele está errado.
if strings.contains(compat_base, "groq.com") && strings.contains(model, "/") {
    fmt.printf("[Init] AVISO: Modelo '%s' parece inválido para Groq. Usando padrão.\n", model)
    model = "llama-3.3-70b-versatile"
}

if !model_ok {
    if strings.contains(compat_base, "openrouter.ai") do model = "openrouter/free"
    else if strings.contains(compat_base, "z.ai") do model = "glm-4.7"
    else if strings.contains(compat_base, "groq.com") do model = "llama-3.3-70b-versatile"
    else do model = "custom-model"
}

    if !compat_key_ok do compat_key = ""
    
    fmt.printf("[Init] Usando Provedor em %s (Modelo: %s).\n", compat_base, model)
    provider := providers.make_compatible_provider(compat_base, compat_key, model)

    // No terminal, mostra o texto conforme chega. O canal Telegram não usa
    // esse caminho (ele trabalha com mensagens completas).
    if !tg_ok {
        providers.enable_cli_streaming(&provider)
    }

    // Inicialização da Memória (Heap)
    workspace := config.get_workspace_path()
    memory := agnt_core.memory_init(workspace)
    
    persistent_mem, db_ok := agnt_core.memory_db_init(workspace)
    if !db_ok {
        fmt.println("[Memory] Aviso: memória persistente indisponível; o agente segue sem ela.")
    }

    // Bootstrap
    is_first_run := agnt_core.bootstrap_memory(memory)

    // Tools
    workspace_tools := tools.make_workspace_tools(workspace)
    web_tools := tools.make_web_tools(workspace)
    mem_tools := tools.make_memory_tools(persistent_mem)
    exec_tools := tools.make_execution_tools(workspace)
    delegate_tools := tools.make_delegation_tools(compat_base, compat_key, model, workspace)

    // Servidores MCP declarados em ~/.agnt/config/mcp.json (opcional).
    mcp_servers, mcp_configs := start_mcp_servers()
    defer stop_mcp_servers(mcp_servers)
    defer mcp.server_config_destroy(&mcp_configs)

    all_tools := make([dynamic]agnt_ports.Tool)
    for t in workspace_tools do append(&all_tools, t)
    for t in web_tools       do append(&all_tools, t)
    for t in mem_tools       do append(&all_tools, t)
    for t in exec_tools      do append(&all_tools, t)
    for t in delegate_tools  do append(&all_tools, t)

    if len(mcp_servers) > 0 {
        mcp_tool_set := tools.make_mcp_tools(mcp_servers[:], mcp_configs.servers)
        defer delete(mcp_tool_set)
        for t in mcp_tool_set do append(&all_tools, t)
    }

    // Aloca Agent no Heap
    agnt := new(agnt_core.Agent)
    agnt.session = session
    agnt.channel = channel
    agnt.provider = provider
    agnt.memory = memory
    agnt.persistent_memory = persistent_mem
    agnt.tools = all_tools
    agnt.is_first_run = is_first_run

    fmt.println("[Init] Agente pronto. Digite algo para começar.")

    agnt_core.agent_loop(agnt)
}
