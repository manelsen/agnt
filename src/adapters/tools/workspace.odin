package tools

import "../../agnt_ports"
import "../../agnt_util"
import "core:os"
import "core:fmt"
import "core:strings"

Workspace_Tool_Data :: struct {
    workspace_path: string,
    // Usados só por `run_shell_command` (sandbox). Os outros tools ignoram.
    state_root: string,
    sandbox:    Sandbox_Plan,
    // Tetos de recurso do `run_shell_command`. Zero = sem teto.
    limits:     Resource_Limits,
}

// Libera um `Workspace_Tool_Data` completo. Chamado pelos destrutores de
// tools: o `data` é compartilhado por todas as tools do conjunto, então ele é
// liberado uma vez, aqui.
workspace_tool_data_destroy :: proc(data: ^Workspace_Tool_Data) {
    if data == nil do return
    if len(data.workspace_path) > 0 do delete(data.workspace_path)
    if len(data.state_root) > 0 do delete(data.state_root)
    if len(data.sandbox.bwrap) > 0 do delete(data.sandbox.bwrap)
    if len(data.sandbox.reason) > 0 do delete(data.sandbox.reason)
    if len(data.sandbox.prlimit) > 0 do delete(data.sandbox.prlimit)
    free(data)
}


// --- Confinamento de caminho ---
//
// Toda tool de arquivo resolve o caminho por aqui. O contrato é simples: só o
// que está dentro de `root` pode ser lido ou escrito. `../`, caminho absoluto e
// symlink para fora são rejeitados com uma mensagem que o modelo consegue usar
// para se corrigir.

// Normaliza `requested` contra `root`. Devolve o caminho absoluto normalizado
// (alocado, quem chama libera) e um motivo quando rejeita.
workspace_resolve :: proc(root, requested: string, allocator := context.allocator) -> (path: string, ok: bool, reason: string) {
    if len(strings.trim_space(requested)) == 0 {
        return "", false, "caminho vazio"
    }
    if requested[0] == '/' {
        return "", false, "caminho absoluto não é permitido; use caminho relativo ao workspace"
    }

    // Normalização lexical: resolve "." e ".." sem tocar no filesystem, para
    // que `write_file` em arquivo novo também funcione.
    parts := make([dynamic]string, 0, 8, allocator)
    defer delete(parts)

    segments := strings.split(requested, "/")
    defer delete(segments)

    for seg in segments {
        switch seg {
        case "", ".":
            continue
        case "..":
            // Subir acima da raiz é ataque, não uso legítimo.
            if len(parts) == 0 do return "", false, "caminho sai do workspace"
            pop(&parts)
        case:
            append(&parts, seg)
        }
    }

    joined := strings.join(parts[:], "/", allocator)
    defer delete(joined)

    // `root` pode ou não terminar em "/": a chave é nunca depender de
    // `trim_suffix`, que devolve fatia do original e não alocação própria.
    root_has_slash := len(root) > 0 && root[len(root)-1] == '/'
    full := root_has_slash ? strings.concatenate({root, joined}, allocator) \
                          : strings.concatenate({root, "/", joined}, allocator)

    if !path_within_root(root, full, allocator) {
        delete(full)
        return "", false, "o caminho resolve para fora do workspace (symlink)"
    }

    return full, true, ""
}

// `full` já está lexicalmente dentro de `root`. Aqui resta saber se algum
// componente existente é symlink que aponta para fora.
//
// Resolve componente a componente: `os.read_link` só serve para o caminho
// final, e precisamos pegar symlink no meio do caminho também.
path_within_root :: proc(root, full: string, allocator := context.allocator) -> bool {
    root_clean := root_normalized(root, allocator)
    defer delete(root_clean) // sempre alocado por `root_normalized`

    prefix := strings.concatenate({root_clean, "/"}, allocator)
    defer delete(prefix)

    if full != root_clean && !strings.has_prefix(full, prefix) {
        return false
    }

    rel := full[len(prefix):] if strings.has_prefix(full, prefix) else ""
    segments := strings.split(rel, "/")
    defer delete(segments)

    // `current` é sempre dono do próprio buffer quando `owned`.
    current := strings.clone(root_clean, allocator)
    defer delete(current)

    for seg in segments {
        if len(seg) == 0 do continue
        next := strings.concatenate({current, "/", seg}, allocator)

        link, link_err := os.read_link(next, allocator)
        if link_err == nil {
            // É symlink: o destino precisa continuar dentro da raiz.
            target_abs := link
            target_owned := false
            if len(target_abs) == 0 || target_abs[0] != '/' {
                if slash := strings.last_index(next, "/"); slash > 0 {
                    target_abs = strings.concatenate({next[:slash], "/", link}, allocator)
                    target_owned = true
                }
            }

            target_clean := root_normalized(target_abs, allocator)
            inside := target_clean == root_clean || strings.has_prefix(target_clean, prefix)
            delete(target_clean)
            if target_owned do delete(target_abs)
            delete(link)

            if !inside {
                delete(next)
                return false
            }

            delete(current)
            current = next
            continue
        }

        delete(current)
        current = next
    }

    return true
}

// Cópia normalizada e sempre alocada (sem barra final), para que o chamador
// possa `delete` sem se preocupar com fatias do original.
root_normalized :: proc(p: string, allocator := context.allocator) -> string {
    parts := make([dynamic]string, 0, 8, allocator)
    defer delete(parts)
    segments := strings.split(p, "/")
    defer delete(segments)
    for seg in segments {
        switch seg {
        case "", ".":
            continue
        case "..":
            if len(parts) > 0 do pop(&parts)
        case:
            append(&parts, seg)
        }
    }
    joined := strings.join(parts[:], "/", allocator)
    defer delete(joined)
    return strings.concatenate({"/", joined}, allocator)
}

// --- List Files ---
list_files_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Workspace_Tool_Data)self

    args := agnt_util.args_parse(args_json)
    defer agnt_util.args_destroy(&args)
    // `path` é opcional: sem argumentos, lista a raiz do workspace.
    if len(strings.trim_space(args_json)) > 0 && !args.ok {
        return {false, "", strings.clone("Argumentos inválidos")}
    }
    requested := agnt_util.args_string(&args, "path")

    target := data.workspace_path
    target_owned := false
    defer if target_owned do delete(target)
    if len(requested) > 0 {
        resolved, resolved_ok, reason := workspace_resolve(data.workspace_path, requested)
        if !resolved_ok {
            return {false, "", fmt.aprintf("Erro: %s", reason)}
        }
        target = resolved
        target_owned = true
    }

    handle, err := os.open(target)
    if err != nil {
        return {false, "", fmt.aprintf("Erro ao abrir workspace: %v", err)}
    }
    defer os.close(handle)

    infos, read_err := os.read_dir(handle, -1, context.allocator)
    if read_err != nil {
        return {false, "", strings.clone("Erro ao ler diretório")}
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

    args := agnt_util.args_parse(args_json)
    defer agnt_util.args_destroy(&args)
    if !args.ok {
        return {false, "", strings.clone("Argumentos inválidos")}
    }
    requested := agnt_util.args_string(&args, "path")

    full_path, resolved, reason := workspace_resolve(data.workspace_path, requested)
    if !resolved {
        return {false, "", fmt.aprintf("Erro: %s", reason)}
    }
    defer delete(full_path)

    content, ok := os.read_entire_file(full_path, context.allocator)
    if ok != nil {
        return {false, "", strings.clone("Arquivo não encontrado ou erro de leitura")}
    }
    defer delete(content)

    return {true, strings.clone(string(content)), ""}
}

// --- Write File ---
write_file_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Workspace_Tool_Data)self

    args := agnt_util.args_parse(args_json)
    defer agnt_util.args_destroy(&args)
    if !args.ok {
        return {false, "", strings.clone("Argumentos inválidos")}
    }
    requested := agnt_util.args_string(&args, "path")
    content := agnt_util.args_string(&args, "content")

    full_path, resolved, reason := workspace_resolve(data.workspace_path, requested)
    if !resolved {
        return {false, "", fmt.aprintf("Erro: %s", reason)}
    }
    defer delete(full_path)

    // Cria diretórios intermediários: o modelo pedir "notas/2026/x.md" é comum.
    if slash := strings.last_index(full_path, "/"); slash > 0 {
        _ = os.make_directory_all(full_path[:slash])
    }

    if err := os.write_entire_file(full_path, transmute([]byte)content); err != nil {
        return {false, "", fmt.aprintf("Erro ao escrever arquivo: %v", err)}
    }

    return {true, strings.clone(fmt.tprintf("Arquivo '%s' escrito com sucesso.", requested)), ""}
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

// O destrutor é dono do `data` compartilhado e do array. O chamador registra
// UM defer; nunca `delete(tools)` separado.
destroy_workspace_tools :: proc(tools: ^[dynamic]agnt_ports.Tool) {
    if tools == nil do return
    if len(tools^) > 0 {
        workspace_tool_data_destroy(cast(^Workspace_Tool_Data)tools[0].data)
    }
    delete(tools^)
    tools^ = nil
}
