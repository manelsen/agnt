package tools

import "../../agnt_ports"
import "../../agnt_util"
import "core:os"
import "core:fmt"
import "core:strings"
import "core:encoding/json"

// --- Run Shell Command ---
run_shell_command_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    Args :: struct { command: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Argumentos inválidos. Esperado: {\"command\": \"...\"}"}
    }

    desc := os.Process_Desc {
        command = []string{"bash", "-c", args.command},
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil {
        return {false, "", fmt.tprintf("Falha ao iniciar processo: %v", err)}
    }
    defer delete(stdout)
    defer delete(stderr)

    output := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&output)

    if len(stdout) > 0 do strings.write_string(&output, string(stdout))
    if len(stderr) > 0 do strings.write_string(&output, string(stderr))
    
    if state.exit_code != 0 {
        fmt.sbprintf(&output, "\n[Exit Code: %d]", state.exit_code)
    }

    return {true, strings.clone(strings.to_string(output)), ""}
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

make_execution_tools :: proc() -> [dynamic]agnt_ports.Tool {
    tools := make([dynamic]agnt_ports.Tool)
    
    append(&tools, agnt_ports.Tool{
        data = nil,
        name = "run_shell_command",
        description = "Executa um comando bash no sistema operacional hospedeiro e retorna a saída (stdout/stderr).",
        parameters_json = `{"type": "object", "properties": {"command": {"type": "string", "description": "Comando bash a ser executado."}}, "required": ["command"]}`,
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
