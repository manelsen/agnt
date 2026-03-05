package tools

import "../../agnt_ports"
import "core:os"
import "core:fmt"
import "core:strings"
import "core:encoding/json"

// --- Web Fetch (Lê uma página via curl) ---
web_fetch_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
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

    content := string(stdout)
    // Limite de 10k caracteres para não estourar o contexto da IA
    limit := 10000
    if len(content) > limit {
        content = content[:limit]
    }

    return {true, content, ""}
}

// --- Web Search (Busca via DuckDuckGo HTML ou similar via curl) ---
// Por simplicidade, vamos usar um endpoint de busca que retorna texto
web_search_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    Args :: struct { query: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Query inválida"}
    }

    fmt.printf("[Tool] Searching: %s\n", args.query)

    // Usando DuckDuckGo Lite (HTML simples) para extrair resultados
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

    // Retorna o HTML bruto por enquanto (a IA consegue extrair informações dele)
    // No futuro, podemos processar para extrair apenas os links/resumos
    content := string(stdout)
    limit := 15000
    if len(content) > limit {
        content = content[:limit]
    }

    return {true, content, ""}
}

make_web_tools :: proc() -> [dynamic]agnt_ports.Tool {
    tools := make([dynamic]agnt_ports.Tool)

    append(&tools, agnt_ports.Tool{
        name = "web_fetch",
        description = "Lê o conteúdo textual de uma URL pública (site, artigo, documentação).",
        parameters_json = `{"type": "object", "properties": {"url": {"type": "string", "description": "URL completa do site"}}, "required": ["url"]}`,
        execute = web_fetch_exec,
    })

    append(&tools, agnt_ports.Tool{
        name = "web_search",
        description = "Realiza uma busca na internet para encontrar informações atualizadas ou sites específicos.",
        parameters_json = `{"type": "object", "properties": {"query": {"type": "string", "description": "Termos da busca"}}, "required": ["query"]}`,
        execute = web_search_exec,
    })

    return tools
}
