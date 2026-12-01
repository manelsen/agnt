package tools

import "../../agnt_ports"
import "../../agnt_util"
import "core:os"
import "core:fmt"
import "core:strings"
import "core:thread"
import "core:time"
import "core:encoding/json"
import "core:sys/linux"

// --- Run Shell Command ---
//
// Três propriedades que este caminho precisa garantir — antes não tinha nenhuma:
//
//  1. o comando roda NO workspace (antes herdava o cwd do agente, que podia
//     ser `/` — medido: `pwd` devolvia `/`);
//  2. existe teto de tempo, e o relógio é do COMANDO inteiro (medido: `sleep
//     30` levava 30,008 s, sem nada cortando);
//  3. quando o tempo estoura, o GRUPO inteiro morre — matar só o `bash` deixa
//     `sleep`/`curl` vivos, e um `sleep 1d` fica órfão para sempre.
//
// O processo nasce líder de sessão (`setsid`) para o item 3 funcionar: sem
// isso `kill(-pgid)` não alcança os netos.
Shell_Timeout    :: 60 * time.Second
Shell_Max_Output :: 256 * 1024   // o runner corta para 32 KB depois

run_shell_command_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Argumentos inválidos. Esperado: {\"command\": \"...\"}"}
    }
    if len(strings.trim_space(args.command)) == 0 {
        return {false, "", "Comando vazio."}
    }

    Args :: struct { command: string, timeout_seconds: int, network: bool }

    // O workspace vem no `data` do tool; nil em teste roda no cwd do agente.
    workspace := ""
    state_root := ""
    // `self == nil` = chamada direta (harness, teste unitário): sem plano de
    // sandbox, roda como antes. Com `data`, o plano é o do boot — e um plano
    // zerado, sem `bwrap`, RECUSA (falha fechada), que é o comportamento certo.
    plan := Sandbox_Plan{ mode = .Off }
    // Tetos de recurso: lidos uma vez no boot e guardados no plano de sandbox.
    // Zero = sem teto. Ausente `prlimit`, não entram no argv.
    limits := Resource_Limits{}
    if self != nil {
        data := cast(^Workspace_Tool_Data)self
        if data != nil {
            workspace = data.workspace_path
            state_root = data.state_root
            plan = data.sandbox
            limits = data.limits
        }
    }

    // Falha fechada: sem `bwrap` e modo `auto`/`required`, não roda. O erro
    // diz o que fazer — recusar sem instrução é indistinguível de bug.
    naked := false
    if plan.mode != .Off && !plan.available {
        return {false, "", sandbox_refusal_message(plan)}
    }
    if plan.mode == .Off {
        // Escape explícito: roda, mas diz na saída para não haver dúvida.
        naked = true
    }

    limit := Shell_Timeout
    if args.timeout_seconds > 0 do limit = time.Duration(args.timeout_seconds) * time.Second

    out_r, out_w, pipe_err := os.pipe()
    if pipe_err != nil {
        return {false, "", fmt.aprintf("Falha ao criar pipe: %v", pipe_err)}
    }

    // O `setsid` continua: o sandbox também precisa de grupo de processos
    // próprio para `kill(-pgid)` no timeout.
    //
    // Com sandbox: `setsid bwrap ... -- bash -c <comando>`. Os argumentos vêm
    // de `sandbox_build_argv`, testado como dado puro.
    argv: []string
    if plan.mode != .Off && plan.available {
        profile := Sandbox_Profile {
            workspace  = workspace,
            state_root = state_root,
            network    = args.network,
            limits     = limits,
        }
        inner := sandbox_build_argv(plan, args.command, profile)
        defer delete(inner)

        // +1 pelo `setsid` — não +2: o slot extra virava um argumento VAZIO no
        // fim do argv, que o bwrap recebia como comando a mais. O `bwrap` de
        // mentira usou `$#` e mostrou 41 argumentos onde deveriam ser 40.
        argv = make([]string, len(inner) + 1, context.allocator)
        argv[0] = "setsid"
        copy(argv[1:], inner)
    } else {
        // Sem bwrap o comando ainda pode ter teto: `prlimit` não precisa de
        // isolamento, só do binário. Ordem: prlimit ... -- sh -c "exec setsid ...".
        limits_argv := sandbox_limits_argv(plan, limits)
        if len(limits_argv) > 0 {
            n := len(limits_argv)
            argv = make([]string, n + 5, context.allocator)
            copy(argv, limits_argv)
            argv[n + 0] = "sh"
            argv[n + 1] = "-c"
            argv[n + 2] = `exec setsid bash -c "$1"`
            argv[n + 3] = "agnt-shell"
            argv[n + 4] = args.command   // último argumento de `sh -c`
            defer delete(limits_argv)
        } else {
            argv = []string{"sh", "-c", `exec setsid bash -c "$1"`, "agnt-shell", args.command}
        }
    }
    defer if plan.mode != .Off && plan.available do delete(argv)

    desc := os.Process_Desc {
        command     = argv,
        working_dir = workspace,
        stdout      = out_w,
        stderr      = out_w,   // mesma ordem: usuário vê stdout e stderr intercalados
    }
    proc_handle, start_err := os.process_start(desc)
    os.close(out_w)   // nossa cópia do write-end; sem isso o read nunca vê EOF
    defer os.close(out_r)

    if start_err != nil {
        return {false, "", fmt.aprintf("Falha ao iniciar processo: %v", start_err)}
    }

    // Leitura em fio separado: esperar o processo e ler no mesmo fio trava
    // para sempre quando um neto herda o fd e não fecha.
    collect := Output_Collector{ file = out_r }
    reader := thread.create_and_start_with_poly_data(&collect, output_reader)

    state, wait_err := os.process_wait(proc_handle, limit)
    timed_out := wait_err == .Timeout || !state.exited

    if timed_out {
        kill_process_group(proc_handle.pid)
        _, _ = os.process_wait(proc_handle, 2 * time.Second)
    }

    thread.join(reader)
    thread.destroy(reader)

    output := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&output)

    // `collect.buf` é liberado DEPOIS de ser lido: o `delete` antes de
    // `string(...)` devolvia memória já devolvida ao alocador (a saída saía
    // como lixo, `\a(\xdd\xeb`).
    defer delete(collect.buf)
    text := string(collect.buf[:])
    if len(text) > Shell_Max_Output do text = text[:Shell_Max_Output]
    if len(text) > 0 do strings.write_string(&output, text)

    if naked && len(text) == 0 {
        fmt.sbprintf(&output, "\n[Sem sandbox: bwrap ausente e AGNT_SHELL_SANDBOX=off]")
    }
    if timed_out {
        fmt.sbprintf(&output, "\n[Timeout: interrompido após %v]", limit)
    } else if state.exit_code != 0 {
        fmt.sbprintf(&output, "\n[Exit Code: %d]", state.exit_code)
    }

    return {true, strings.clone(strings.to_string(output)), ""}
}

Output_Collector :: struct {
    file: ^os.File,
    buf:  [dynamic]byte,
}

output_reader :: proc(c: ^Output_Collector) {
    buf: [4096]u8
    for {
        n, err := os.read(c.file, buf[:])
        if n > 0 do append(&c.buf, ..buf[:n])
        if err != nil || n == 0 do break
        if len(c.buf) >= Shell_Max_Output * 2 do break   // teto duro de memória
    }
}

// `kill(-pgid)` alcança o grupo: sinal negativo é o detalhe que faz funcionar.
// Se o processo não virou líder de sessão, cai para o pid — melhor que não
// matar nada.
kill_process_group :: proc(pid: int) {
    p := linux.Pid(pid)
    if _, errno := linux.getpgid(p); errno == .NONE {
        linux.kill(-p, .SIGKILL)
    }
    linux.kill(p, .SIGKILL)
}

// --- Run Python Script ---
run_python_script_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    Args :: struct { script: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Argumentos inválidos. Esperado: {\"script\": \"...\"}"}
    }

    // Nome aleatório e modo 0600: este arquivo é código que será executado.
    // Um nome previsível permitiria a outro usuário plantar conteúdo em /tmp.
    tmp_file, wrote := agnt_util.temp_file_write_once("agnt_py", transmute([]byte)args.script)
    if !wrote {
        return {false, "", "Falha ao criar arquivo python temporário."}
    }
    defer {
        os.remove(tmp_file)
        delete(tmp_file)
    }

    desc := os.Process_Desc {
        command = []string{"python3", tmp_file},
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil {
        return {false, "", fmt.tprintf("Falha ao iniciar python3: %v", err)}
    }
    defer delete(stdout)
    defer delete(stderr)

    output := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&output)

    if len(stdout) > 0 do strings.write_string(&output, string(stdout))
    if len(stderr) > 0 do strings.write_string(&output, string(stderr))

    if state.exit_code != 0 {
        fmt.sbprintf(&output, "\n[Python Exit Code: %d]", state.exit_code)
    }

    return {true, strings.clone(strings.to_string(output)), ""}
}

make_execution_tools :: proc(workspace_path := "", state_root := "") -> [dynamic]agnt_ports.Tool {
    tools := make([dynamic]agnt_ports.Tool)

    // `run_shell_command` recebe o workspace: sem ele o comando roda no cwd do
    // agente (que pode ser `/`) em vez de onde o modelo acha que está.
    shell_data := new(Workspace_Tool_Data)
    shell_data.workspace_path = strings.clone(workspace_path)

    // Sandbox: detecção feita UMA vez (aqui), não por comando — são centenas de
    // comandos por sessão e um `which` em cada um seria fork desnecessário.
    mode := sandbox_mode_from_env()
    shell_data.sandbox = sandbox_detect(mode)
    shell_data.limits = sandbox_limits_from_env()
    shell_data.state_root = strings.clone(state_root)

    append(&tools, agnt_ports.Tool{
        data = shell_data,
        name = "run_shell_command",
        description = "Executa um comando bash no sistema operacional hospedeiro e retorna a saída (stdout/stderr).",
        parameters_json = `{"type": "object", "properties": {"command": {"type": "string", "description": "Comando bash a ser executado."}, "timeout_seconds": {"type": "integer", "description": "Teto de tempo em segundos (padrão 60)."}, "network": {"type": "boolean", "description": "Libera rede dentro do sandbox (padrão false)."}}, "required": ["command"]}`,
        execute = run_shell_command_exec,
    })

    append(&tools, agnt_ports.Tool{
        data = nil,
        name = "run_python_script",
        description = "Executa um script Python 3 e retorna a saída. Útil para cálculos, processamento de dados e scripts complexos.",
        parameters_json = `{"type": "object", "properties": {"script": {"type": "string", "description": "Código fonte Python completo."}}, "required": ["script"]}`,
        execute = run_python_script_exec,
    })

    return tools
}

// Libera o `data` compartilhado do `run_shell_command`. Chamar depois de
// `delete(tools)`; quem usa as tools para o processo inteiro (`main.odin`) não
// precisa, quem cria por chamada (`delegation.odin`) precisa.
destroy_execution_tools :: proc(tools: [dynamic]agnt_ports.Tool) {
    if len(tools) > 0 && tools[0].data != nil {
        data := cast(^Workspace_Tool_Data)tools[0].data
        delete(data.workspace_path)
        delete(data.state_root)
        if len(data.sandbox.bwrap) > 0 do delete(data.sandbox.bwrap)
        if len(data.sandbox.reason) > 0 do delete(data.sandbox.reason)
        free(data)
    }
}
