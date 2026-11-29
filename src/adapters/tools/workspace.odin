package tools

import "../../agnt_ports"
import "core:os"
import "core:fmt"
import "core:strings"
import "core:encoding/json"
import "core:path/filepath"

Workspace_Tool_Data :: struct {
    workspace_path: string,
}

// --- List Files ---
list_files_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Workspace_Tool_Data)self
    
    handle, err := os.open(data.workspace_path)
    if err != nil {
        return {false, "", fmt.tprintf("Erro ao abrir workspace: %v", err)}
    }
    defer os.close(handle)

    infos, read_err := os.read_dir(handle, -1, context.allocator)
    if read_err != nil {
        return {false, "", "Erro ao ler diretório"}
    }
    defer {
        for info in infos {
            os.file_info_delete(info, context.allocator)
        }
        delete(infos)
    }

    sb := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&sb)

    for info in infos {
        fmt.sbprintf(&sb, "- %s (%d bytes)\n", info.name, info.size)
    }

    return {true, strings.clone(strings.to_string(sb)), ""}
}

// --- Read File ---
read_file_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Workspace_Tool_Data)self
    
    // Parse args
    Args :: struct { path: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Argumentos inválidos"}
    }

    full_path, _ := filepath.join({data.workspace_path, args.path}, context.allocator)
    defer delete(full_path)

    content, ok := os.read_entire_file(full_path, context.allocator)
    if ok != nil {
        return {false, "", "Arquivo não encontrado ou erro de leitura"}
    }
    defer delete(content)

    return {true, strings.clone(string(content)), ""}
}

// --- Write File ---
write_file_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Workspace_Tool_Data)self
    
    Args :: struct { path: string, content: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Argumentos inválidos"}
    }

    full_path, _ := filepath.join({data.workspace_path, args.path}, context.allocator)
    defer delete(full_path)

    if err := os.write_entire_file(full_path, transmute([]byte)args.content); err != nil {
        return {false, "", fmt.tprintf("Erro ao escrever arquivo: %v", err)}
    }

    return {true, strings.clone(fmt.tprintf("Arquivo '%s' escrito com sucesso.", args.path)), ""}
}

make_workspace_tools :: proc(workspace_path: string) -> [dynamic]agnt_ports.Tool {
    tools := make([dynamic]agnt_ports.Tool)
    
    data := new(Workspace_Tool_Data)
    data.workspace_path = strings.clone(workspace_path)

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "list_files",
        description = "Lista todos os arquivos presentes no seu workspace.",
        parameters_json = `{"type": "object", "properties": {}}`,
        execute = list_files_exec,
    })

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "read_file",
        description = "Lê o conteúdo de um arquivo específico do workspace.",
        parameters_json = `{"type": "object", "properties": {"path": {"type": "string", "description": "Nome do arquivo (ex: IDENTITY.md)"}}, "required": ["path"]}`,
        execute = read_file_exec,
    })

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "write_file",
                resource = "workspace",
        description = "Cria ou sobrescreve um arquivo no workspace com o conteúdo fornecido.",
        parameters_json = `{"type": "object", "properties": {"path": {"type": "string", "description": "Nome do arquivo"}, "content": {"type": "string", "description": "Conteúdo completo do arquivo"}}, "required": ["path", "content"]}`,
        execute = write_file_exec,
    })

    return tools
}
