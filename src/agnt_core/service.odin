package agnt_core

import "core:os"
import "core:fmt"
import "core:path/filepath"

// Conteúdo da unidade systemd, como função pura para poder ser testada sem
// instalar nada.
//
// KillSignal/TimeoutStopSec casam com o shutdown da RFC 002: o SIGTERM pede
// parada, o agente termina o turno corrente e sai. 90 s cobre o pior caso
// documentado (prazo de turno + fechamento do banco); passou disso, o systemd
// mata — e aí voltamos ao estado sujo.
service_unit_content :: proc(exe_path: string, home: string) -> string {
    return fmt.aprintf(`[Unit]
Description=Agnt AI Agent Service
After=network.target
StartLimitIntervalSec=300
StartLimitBurst=5

[Service]
ExecStart=%s
Restart=always
RestartSec=5
KillSignal=SIGTERM
TimeoutStopSec=90
StandardOutput=journal
StandardError=journal
LogRateLimitIntervalSec=30s
LogRateLimitBurst=1000
Environment=PATH=/usr/bin:/usr/local/bin
WorkingDirectory=%s

[Install]
WantedBy=default.target
`, exe_path, home)
}

handle_service_command :: proc(args: []string) {
    if len(args) < 2 {
        fmt.println("Uso: agnt service [install|uninstall|start|stop|restart|status]")
        return
    }

    cmd := args[1]
    
    home, _ := os.lookup_env("HOME", context.allocator)
    service_dir, _ := filepath.join({home, ".config/systemd/user"}, context.allocator)
    service_path, _ := filepath.join({service_dir, "agnt.service"}, context.allocator)

    if len(os.args) > 0 && os.args[0] == "agnt" {
        fmt.println("[Aviso] O binário foi chamado pelo nome; no serviço isso depende do PATH.\n" +
                    "        Para evitar surpresas, rode 'agnt service install' usando o caminho completo do binário.")
    }

    switch cmd {
    case "install":
        // Pega o caminho absoluto do executável atual
        exe_path, _ := filepath.abs(os.args[0], context.allocator)
        
        service_content := service_unit_content(exe_path, home)

        if dir_err := os.make_directory_all(service_dir); dir_err != nil && dir_err != .Exist {
            fmt.printf("❌ Falha ao criar %s: %v\n", service_dir, dir_err)
            return
        }
        if os.write_entire_file(service_path, transmute([]byte)service_content) == nil {
            run_systemctl("daemon-reload")
            run_systemctl("enable", "agnt.service")
            fmt.println("✅ Serviço instalado e habilitado com sucesso!")
            fmt.println("Use 'agnt service start' para iniciar.")
        } else {
            fmt.println("❌ Falha ao escrever arquivo de serviço.")
        }

    case "uninstall":
        run_systemctl("stop", "agnt.service")
        run_systemctl("disable", "agnt.service")
        os.remove(service_path)
        run_systemctl("daemon-reload")
        fmt.println("✅ Serviço removido.")

    case "start", "stop", "restart", "status":
        run_systemctl(cmd, "agnt.service")

    case:
        fmt.printf("Comando desconhecido: %s\n", cmd)
    }
}

run_systemctl :: proc(args: ..string) -> (ok: bool) {
    full_args := make([dynamic]string, context.allocator)
    defer delete(full_args)
    
    append(&full_args, "systemctl", "--user")
    for a in args do append(&full_args, a)

    desc := os.Process_Desc {
        command = full_args[:],
    }
    
    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err == nil && len(stdout) > 0 {
        fmt.print(string(stdout))
    }
    if err == nil && len(stderr) > 0 {
        fmt.print(string(stderr))
    }
    if err != nil {
        fmt.printf("[Erro] Falha ao executar systemctl: %v\n", err)
        return false
    }
    if state.exit_code != 0 {
        fmt.printf("[Aviso] systemctl retornou código %d. Em ambientes sem systemd (containers) isso é esperado.\n", state.exit_code)
        return false
    }
    return true
}
