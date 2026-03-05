package agnt_core

import "core:os"
import "core:fmt"
import "core:strings"
import "core:path/filepath"

handle_service_command :: proc(args: []string) {
    if len(args) < 2 {
        fmt.println("Uso: agnt service [install|uninstall|start|stop|restart|status]")
        return
    }

    cmd := args[1]
    
    home, _ := os.lookup_env("HOME", context.allocator)
    service_dir, _ := filepath.join({home, ".config/systemd/user"}, context.allocator)
    service_path, _ := filepath.join({service_dir, "agnt.service"}, context.allocator)

    switch cmd {
    case "install":
        // Pega o caminho absoluto do executável atual
        exe_path, _ := filepath.abs(os.args[0], context.allocator)
        
        service_content := fmt.tprintf(`[Unit]
Description=Agnt AI Agent Service
After=network.target

[Service]
ExecStart=%s
Restart=always
RestartSec=5
Environment=PATH=/usr/bin:/usr/local/bin
WorkingDirectory=%s

[Install]
WantedBy=default.target
`, exe_path, home)

        os.make_directory(service_dir)
        if os.write_entire_file(service_path, transmute([]byte)service_content) == 0 {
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

run_systemctl :: proc(args: ..string) {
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
}
