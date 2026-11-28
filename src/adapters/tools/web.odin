package tools

import "../../agnt_ports"
import "core:os"
import "core:fmt"
import "core:strings"
import "core:encoding/json"
import "core:path/filepath"
import "core:time"

Web_Tool_Data :: struct {
    workspace_path: string,
}

// --- Web Fetch (Lê uma página e salva no workspace) ---
web_fetch_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Web_Tool_Data)self
    
    Args :: struct { url: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "URL inválida"}
    }

    fmt.printf("[Tool] Fetching URL: %s\n", args.url)

    desc := os.Process_Desc {
        command = []string{"curl", "-sL", args.url},
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil || state.exit_code != 0 {
        return {false, "", "Falha ao acessar a página"}
    }
    defer delete(stdout)
    defer delete(stderr)

    // Gera um nome de arquivo baseado no timestamp
    ts := time.now()._nsec
    filename := fmt.tprintf("web_fetch_%d.txt", ts)
    
    // Garante que o subdiretório downloads existe
    downloads_dir, _ := filepath.join({data.workspace_path, "downloads"}, context.allocator)
    defer delete(downloads_dir)
    os.make_directory(downloads_dir)

    full_path, _ := filepath.join({downloads_dir, filename}, context.allocator)
    defer delete(full_path)

    // Salva o conteúdo COMPLETO
    if write_err := os.write_entire_file(full_path, stdout); write_err != nil {
        fmt.println("[Tool Error] Falha ao salvar cache da web:", write_err)
    }

    content := string(stdout)
    limit := 5000
    is_truncated := len(content) > limit
    
    preview := content
    if is_truncated {
        preview = content[:limit]
    }

    res_msg := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&res_msg)

    fmt.sbprintf(&res_msg, "Conteúdo completo salvo em: downloads/%s\n\n", filename)
    if is_truncated {
        fmt.sbprintf(&res_msg, "--- PREVIEW (Primeiros %d caracteres) ---\n%s\n--- FIM DO PREVIEW ---", limit, preview)
    } else {
        fmt.sbprintf(&res_msg, "--- CONTEÚDO ---\n%s", preview)
    }

    return {true, strings.clone(strings.to_string(res_msg)), ""}
}

// --- Web Search ---
web_search_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    // (Lógica permanece similar, mas agora usa data.workspace_path se necessário)
    Args :: struct { query: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Query inválida"}
    }

    fmt.printf("[Tool] Searching: %s\n", args.query)
    search_url := fmt.tprintf("https://duckduckgo.com/html/?q=%s", strings.replace_all(args.query, " ", "+"))
    
    desc := os.Process_Desc {
        command = []string{"curl", "-sL", "-A", "Mozilla/5.0", search_url},
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    if err != nil || state.exit_code != 0 {
        return {false, "", "Falha na busca"}
    }
    defer delete(stdout)
    defer delete(stderr)

    content := string(stdout)
    limit := 10000
    if len(content) > limit do content = content[:limit]

    return {true, strings.clone(content), ""}
}

make_web_tools :: proc(workspace_path: string) -> [dynamic]agnt_ports.Tool {
    tools := make([dynamic]agnt_ports.Tool)
    
    data := new(Web_Tool_Data)
    data.workspace_path = strings.clone(workspace_path)

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "web_fetch",
        description = "Lê uma URL e salva o conteúdo completo no workspace. Retorna um preview para você.",
        parameters_json = `{"type": "object", "properties": {"url": {"type": "string", "description": "URL completa"}}, "required": ["url"]}`,
        execute = web_fetch_exec,
    })

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "web_search",
        description = "Busca na internet via DuckDuckGo.",
        parameters_json = `{"type": "object", "properties": {"query": {"type": "string", "description": "Termos de busca"}}, "required": ["query"]}`,
        execute = web_search_exec,
    })

    return tools
}
