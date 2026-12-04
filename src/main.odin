package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "agnt_types"
import "agnt_core" 
import "agnt_ports"
import "config"
import "adapters/channels"
import "adapters/providers"
import "adapters/tools"
import mcp "adapters/mcp"

// Banco aberto pelo processo, para o hook de shutdown fechar com checkpoint.
// Global porque Odin não tem closure e `shutdown_register` recebe um `proc()`.
g_persistent_mem: ^agnt_core.Memory_DB

close_persistent_memory :: proc() {
    if g_persistent_mem != nil {
        fmt.println("[Core] Fechando banco (wal_checkpoint + close).")
        agnt_core.memory_db_close(g_persistent_mem)
        g_persistent_mem = nil
    }
}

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
            last_error := mcp.server_last_error(server)
            fmt.printf("[MCP] Servidor '%s' não listou ferramentas: %s\n", cfg.name, last_error)
            delete(last_error)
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

    // Aloca Session no Heap. A conversa anterior é retomada de `session.json`
    // (RFC 005 §2.1): reiniciar o processo não é mais sinônimo de esquecer.
    state_root := config.get_state_root()
    session := new(agnt_types.Session)
    restored, restored_ok := agnt_core.session_load(state_root)
    session^ = restored
    if restored_ok && len(session.messages) > 0 {
        valid := agnt_core.session_valid_prefix(session.messages[:])
        if valid < len(session.messages) {
            fmt.printf("[Sessão] %d mensagem(ns) de um turno interrompido descartada(s).\n",
                len(session.messages) - valid)
            // O rabo inválido é liberado: `assistant(tool_calls)` sem resultado
            // é exatamente o que a API recusa (RFC 005 §2.1).
            for i in valid ..< len(session.messages) {
                agnt_core.free_message_strings(&session.messages[i])
            }
            resize(&session.messages, valid)
        }
        fmt.printf("[Sessão] retomando conversa anterior (%d mensagens).\n", len(session.messages))
    }

    // Parada limpa: instalar ANTES do loop, para um `systemctl stop` durante a
    // inicialização também ser tratado (RFC 002 §2.2).
    agnt_core.install_signal_handlers()

    // Instância única sobre o diretório de estado. Dois agentes no mesmo
    // AGNT_HOME disputam o mesmo bot, o mesmo SQLite e a mesma unidade.
    state_lock, lock_ok, owner_pid := agnt_core.acquire_state_lock(config.get_state_root())
    if !lock_ok {
        if owner_pid > 0 {
            fmt.printf("[Erro] Já existe um agente rodando neste diretório de estado (PID %d).\n", owner_pid)
        } else {
            fmt.println("[Erro] Já existe um agente rodando neste diretório de estado.")
        }
        fmt.println("       Estado: ", config.get_state_root())
        fmt.println("       Encerre o outro, use outro AGNT_HOME, ou force com AGNT_ALLOW_MULTI=1.")
        os.exit(1)
    }
    defer agnt_core.release_state_lock(&state_lock)

    // Seleção de canal (CLI por padrão, Telegram se token for provido)
    channel: agnt_ports.Channel
    telegram_token, tg_ok := config.get_env("TELEGRAM_TOKEN")
    if tg_ok {
        fmt.println("[Init] Usando Telegram Channel.")
        tg_api_base, tg_base_ok := config.get_env("TELEGRAM_API_BASE")
        channel = channels.make_telegram_channel(telegram_token, tg_base_ok ? tg_api_base : "", config.get_workspace_path())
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
    defer providers.destroy_compatible_provider(&provider)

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
    net_tools := tools.make_net_tools(workspace, config.get_config_path())
    mem_tools := tools.make_memory_tools(persistent_mem)
    exec_tools := tools.make_execution_tools(workspace, config.get_state_root())
    delegate_tools := tools.make_delegation_tools(compat_base, compat_key, model, workspace, config.get_state_root())

    // As tools vivem até o fim do `agent_loop`; um `defer` por conjunto libera
    // o `data` compartilhado e o array na ordem correta. Sem isso, o processo
    // de longa duração nunca libera o `data` das tools criadas uma vez no boot.
    defer tools.destroy_workspace_tools(&workspace_tools)
    defer tools.destroy_web_tools(&web_tools)
    defer tools.destroy_net_tools(&net_tools)
    defer tools.destroy_memory_tools(&mem_tools)
    defer tools.destroy_execution_tools(&exec_tools)
    defer tools.destroy_delegation_tools(&delegate_tools)

    // Servidores MCP declarados em ~/.agnt/config/mcp.json (opcional).
    mcp_servers, mcp_configs := start_mcp_servers()
    defer stop_mcp_servers(mcp_servers)
    defer mcp.server_config_destroy(&mcp_configs)

    // `all_tools` guarda cópias das structs; as strings e o `data` pertencem
    // a `mcp_tool_set`, que precisa viver até depois do `agent_loop`. Um
    // `defer` no bloco `if` liberava as tools assim que o bloco terminava.
    mcp_tool_set: [dynamic]agnt_ports.Tool
    defer tools.destroy_mcp_tools(&mcp_tool_set)

    all_tools := make([dynamic]agnt_ports.Tool)
    for t in workspace_tools do append(&all_tools, t)
    for t in web_tools       do append(&all_tools, t)
    for t in net_tools       do append(&all_tools, t)
    for t in mem_tools       do append(&all_tools, t)
    for t in exec_tools      do append(&all_tools, t)
    for t in delegate_tools  do append(&all_tools, t)

    if len(mcp_servers) > 0 {
        mcp_tool_set = tools.make_mcp_tools(mcp_servers[:], mcp_configs.servers)
        for t in mcp_tool_set do append(&all_tools, t)
    }
    defer delete(all_tools)

    // Prazo de turno e hooks de saída. O banco é fechado no shutdown para o
    // `-wal` ser consolidado; a trava é liberada pelo kernel, mas liberar aqui
    // deixa o arquivo limpo para quem olhar depois.
    deadline := agnt_core.turn_deadline_from_env()
    if deadline > 0 {
        fmt.printf("[Init] Prazo por turno: %v (AGNT_TURN_DEADLINE).\n", deadline)
    } else {
        fmt.println("[Init] AVISO: prazo por turno DESATIVADO (AGNT_TURN_DEADLINE=0).")
    }
    // Odin não tem closure: o hook lê um global do pacote.
    g_persistent_mem = persistent_mem
    agnt_core.shutdown_register(close_persistent_memory)

    // Aloca Agent no Heap
    agnt := new(agnt_core.Agent)
    agnt.session = session
    agnt.channel = channel
    agnt.provider = provider
    agnt.memory = memory
    agnt.persistent_memory = persistent_mem
    agnt.tools = all_tools
    agnt.is_first_run = is_first_run
    agnt.turn_deadline = deadline

    // Estado do sandbox, dito UMA vez. O que se quer evitar é "achava que
    // estava isolado": modo, disponibilidade e consequência na mesma linha.
    shell_plan := tools.sandbox_detect(tools.sandbox_mode_from_env())
    switch {
    case shell_plan.mode == .Off:
        fmt.println("[AVISO] run_shell_command SEM isolamento (AGNT_SHELL_SANDBOX=off):")
        fmt.println("        o comando tem rede e lê toda a sua $HOME.")
    case shell_plan.available:
        fmt.printf("[Sandbox] run_shell_command isolado por %s (modo %s, rede cortada por padrão).\n",
            shell_plan.bwrap, tools.sandbox_mode_name(shell_plan.mode))
    case:
        fmt.printf("[AVISO] %s — run_shell_command será RECUSADO (modo %s).\n",
            shell_plan.reason, tools.sandbox_mode_name(shell_plan.mode))
        fmt.println("        Instale bubblewrap, ou use AGNT_SHELL_SANDBOX=off para rodar sem isolamento.")
    }

    // Sessão e agenda vivem no diretório de estado; o laço grava ao fim do
    // turno e o canal consulta a agenda.
    agnt.state_root = state_root

    // Webhook de gatilho: só sobe com token (RFC 005 §2.6).
    hook_token, hook_ok := config.get_env("AGNT_HOOK_TOKEN")
    hook_port := agnt_core.HTTP_HOOK_PORT_DEFAULT
    if port_str, port_ok := config.get_env("AGNT_HOOK_PORT"); port_ok {
        if parsed, parse_ok := strconv.parse_int(port_str); parse_ok && parsed > 0 && parsed < 65536 {
            hook_port = parsed
        }
    }
    if hook_ok do _ = agnt_core.webhook_start(hook_port, hook_token)
    agnt_core.shutdown_register(agnt_core.webhook_stop)

    // O MESMO laço: o canal de agenda envolve o canal escolhido acima e devolve
    // o que vencer primeiro — digitado, agendado ou recebido pelo webhook.
    grace := i64(agnt_core.DEFAULT_SCHEDULE_GRACE)
    if grace_str, grace_ok := config.get_env("AGNT_SCHEDULE_GRACE"); grace_ok {
        if parsed, parse_ok := strconv.parse_int(grace_str); parse_ok && parsed >= 0 {
            grace = i64(parsed)
        }
    }
    schedule_channel := agnt_core.make_schedule_channel(state_root, channel, grace)
    agnt.channel = schedule_channel

    fmt.println("[Init] Agente pronto. Digite algo para começar.")

    agnt_core.agent_loop(agnt)

    // Até 2 s para o log/destino receber a última resposta antes de destruir.
    agnt_core.schedule_channel_flush(&schedule_channel, 2000)
    agnt_core.schedule_channel_destroy(&schedule_channel)

    // Saída normal (EOF no CLI, /exit, canal fechado) também passa pela limpeza:
    // fechar o banco sem checkpoint era exatamente o estado sujo que a RFC 002
    // quer evitar, e isso vale para `Ctrl-D` tanto quanto para `SIGTERM`.
    fmt.println("[Core] Encerrando: liberando recursos.")
    agnt_core.shutdown_run()
}
