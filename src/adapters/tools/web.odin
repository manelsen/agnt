package tools

import "../../agnt_ports"
import "../../agnt_util"
import "core:os"
import "core:fmt"
import "core:strings"
import "core:path/filepath"
import "core:time"
import "core:strconv"

Web_Tool_Data :: struct {
    workspace_path: string,
}

// --- Web Fetch (Lê uma página e salva no workspace) ---
// `web_fetch` roda no host, então uma URL privada/loopback é SSRF contra
// serviços que o sandbox não deveria alcançar. Nomes DNS ainda podem resolver
// para faixas privadas; esta checagem cobre literais e os nomes óbvios.
@(private)
host_is_local :: proc(host: string) -> bool {
    h := strings.to_lower(strings.trim_space(host), context.temp_allocator)
    if strings.has_suffix(h, ".") do h = h[:len(h)-1]

    if h == "localhost" || h == "localhost.localdomain" || strings.has_suffix(h, ".localhost") do return true
    if strings.has_suffix(h, ".local") || strings.has_suffix(h, ".internal") do return true

    if strings.contains(h, ":") {
        if h == "::1" do return true
        if strings.has_prefix(h, "fe80:") || strings.has_prefix(h, "fc") || strings.has_prefix(h, "fd") do return true
        if strings.has_prefix(h, "::ffff:") do return host_is_local(h[len("::ffff:"):])
        return false
    }

    if strings.has_prefix(h, "127.") do return true
    parts := strings.split(h, ".", context.temp_allocator)
    if len(parts) != 4 do return false
    vals: [4]int
    for part, i in parts {
        v, ok := strconv.parse_int(part)
        if !ok || v < 0 || v > 255 do return false
        vals[i] = v
    }
    a, b := vals[0], vals[1]
    return a == 0 || a == 10 || a == 127 ||
        (a == 169 && b == 254) ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168) ||
        (a == 100 && b >= 64 && b <= 127) ||
        (a == 198 && (b == 18 || b == 19)) ||
        a >= 224
}

web_fetch_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Web_Tool_Data)self

    args := agnt_util.args_parse(args_json)
    defer agnt_util.args_destroy(&args)
    if !args.ok {
        return {false, "", strings.clone("URL inválida")}
    }
    url := agnt_util.args_string(&args, "url")

    // `curl` roda no host, fora do bwrap. Sem esta validação uma URL
    // `file:///...` leria arquivos do host e os gravaria no workspace.
    parsed, url_ok := agnt_util.url_parse(url)
    if !url_ok {
        return {false, "", strings.clone("URL inválida: use http:// ou https://")}
    }
    local := host_is_local(parsed.host)
    allowed_by_env := net_env_allows(parsed.host)
    agnt_util.url_destroy(&parsed)
    if local {
        return {false, "", strings.clone("URL local/privada não permitida (SSRF)")}
    }
    if !allowed_by_env {
        return {false, "", strings.clone("Host não permitido pela AGNT_NET_ALLOW")}
    }

    fmt.printf("[Tool] Fetching URL: %s\n", url)

    desc := os.Process_Desc {
        command = []string{
            // `--proto`/`--proto-redir` fecham esquemas como file:// e
            // gopher:// também em redirects; a validação acima é a primeira
            // barreira, esta é a defesa em profundidade.
            "curl", "-sL", "--proto", "=http,https", "--proto-redir", "=http,https",
            "--max-time", "30", "-A", "Mozilla/5.0", url,
            // status HTTP ao final, para diferenciar 404 de página vazia
            "-w", "\n%{http_code}",
        },
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    // O processo pode falhar antes do status: os buffers voltam alocados e
    // precisam ser liberados em TODOS os caminhos, inclusive no erro.
    defer delete(stdout)
    defer delete(stderr)
    if err != nil || state.exit_code != 0 {
        return {false, "", strings.clone("Falha ao acessar a página (rede ou URL inválida)")}
    }

    raw := string(stdout)
    http_status := 0
    if nl := strings.last_index_byte(raw, '\n'); nl >= 0 {
        if v, ok := strconv.parse_int(strings.trim_space(raw[nl + 1:])); ok {
            http_status = v
            raw = raw[:nl]
        }
    }
    if http_status >= 400 {
        return {false, "", fmt.aprintf("A página respondeu HTTP %d", http_status)}
    }
    if len(raw) == 0 {
        return {false, "", strings.clone("A página retornou conteúdo vazio")}
    }

    // Gera um nome de arquivo baseado no timestamp
    ts := time.now()._nsec
    filename := fmt.tprintf("web_fetch_%d.txt", ts)
    
    // Garante que o subdiretório downloads existe
    downloads_dir, _ := filepath.join({data.workspace_path, "downloads"}, context.allocator)
    defer delete(downloads_dir)
    os.make_directory(downloads_dir)

    full_path, _ := filepath.join({downloads_dir, filename}, context.allocator)
    defer delete(full_path)

    // Salva o conteúdo COMPLETO (bruto, para consulta posterior)
    if write_err := os.write_entire_file(full_path, transmute([]byte)raw); write_err != nil {
        fmt.println("[Tool Error] Falha ao salvar cache da web:", write_err)
    }

    // O modelo recebe texto legível, não HTML com scripts e estilos.
    // HTML é detectado pelo começo do documento ou pela presença de tags.
    head_lower := strings.to_lower(raw[:min(len(raw), 200)])
    is_html := strings.contains(head_lower, "<html") || strings.contains(head_lower, "<!doctype")
    delete(head_lower)
    content := is_html ? html_to_text(raw) : raw
    limit := 8000
    is_truncated := len(content) > limit
    
    preview := content
    if is_truncated {
        preview = content[:limit]
    }

    // `aprintf` aloca e formata usando o mesmo alocador; a memória de `content`
    // só pode ser liberada depois que a formatação terminar.
    out: string
    if is_truncated {
        out = fmt.aprintf("Conteúdo completo salvo em: downloads/%s\n\n--- PREVIEW (Primeiros %d caracteres) ---\n%s\n--- FIM DO PREVIEW ---", filename, limit, preview)
    } else {
        out = fmt.aprintf("Conteúdo completo salvo em: downloads/%s\n\n--- CONTEÚDO ---\n%s", filename, preview)
    }
    if is_html do delete(content)

    return {true, out, ""}
}

// --- Web Search ---
web_search_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    // (Lógica permanece similar, mas agora usa data.workspace_path se necessário)
    args := agnt_util.args_parse(args_json)
    defer agnt_util.args_destroy(&args)
    if !args.ok {
        return {false, "", strings.clone("Query inválida")}
    }
    query := agnt_util.args_string(&args, "query")
    if !net_env_allows("duckduckgo.com") {
        return {false, "", strings.clone("Busca bloqueada pela AGNT_NET_ALLOW")}
    }

    fmt.printf("[Tool] Searching: %s\n", query)

    encoded := url_encode(query)
    defer delete(encoded)
    search_url := fmt.tprintf("https://duckduckgo.com/html/?q=%s", encoded)

    desc := os.Process_Desc {
        command = []string{
            "curl", "-sL", "--max-time", "30", "-A", "Mozilla/5.0", search_url,
            "-w", "\n%{http_code}",
        },
    }

    state, stdout, stderr, err := os.process_exec(desc, context.allocator)
    defer delete(stdout)
    defer delete(stderr)
    if err != nil || state.exit_code != 0 {
        detail := err != nil ? fmt.aprintf("%v", err) : fmt.aprintf("curl saiu com código %d", state.exit_code)
        msg := fmt.aprintf("Falha na busca (rede indisponível ou serviço bloqueado): %s", detail)
        delete(detail)
        return {false, "", msg}
    }

    raw := string(stdout)
    http_status := 0
    if nl := strings.last_index_byte(raw, '\n'); nl >= 0 {
        if code, ok := strconv.parse_int(strings.trim_space(raw[nl + 1:])); ok {
            http_status = code
            raw = raw[:nl]
        }
    }

    // HTTP 000 = curl não conseguiu conectar; o corpo é vazio e não há busca.
    if http_status == 0 {
        err_detail := strings.trim_space(string(stderr))
        if len(err_detail) > 200 do err_detail = err_detail[:200]
        if len(err_detail) > 0 {
            return {false, "", fmt.aprintf("Falha de rede na busca: %s", err_detail)}
        }
        return {false, "", strings.clone("Falha de rede na busca (sem conexão com o DuckDuckGo)")}
    }
    if http_status >= 400 {
        return {false, "", fmt.aprintf("O DuckDuckGo respondeu HTTP %d (busca bloqueada ou indisponível)", http_status)}
    }

    if len(raw) == 0 {
        return {false, "", strings.clone("A busca não retornou conteúdo")}
    }

    // O modelo não deve receber o HTML inteiro da página de resultados:
    // extrai título/URL/trecho.
    results, ok := extract_search_results(raw)
    if ok && len(results) > 0 {
        return {true, results, ""}
    }

    // Fallback: texto limpo da página (melhor que HTML cru).
    text := html_to_text(raw)
    limit := 10000
    preview := len(text) > limit ? text[:limit] : text
    out := fmt.aprintf("Nenhum resultado estruturado encontrado. Texto da página de busca:\n\n%s", preview)
    delete(text)

    return {true, out, ""}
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

// Extrai resultados da página HTML do DuckDuckGo (versão sem JavaScript).
// Cada resultado é formatado como "1. Título — URL\n   trecho".
extract_search_results :: proc(html: string, allocator := context.allocator) -> (out: string, ok: bool) {
    sb := strings.builder_make(allocator)
    defer strings.builder_destroy(&sb)

    rest := html
    count := 0
    // Garante progresso mesmo com HTML inesperado: um resultado com título
    // vazio (len 0) deixava `rest` no mesmo lugar para sempre.
    for count < 10 && len(rest) > 0 {
        marker := strings.index(rest, "result__a")
        if marker < 0 do break
        rest = rest[marker + len("result__a"):]

        // O atributo class/href vem antes do ">"; o título é o texto da tag <a>.
        title, title_ok := anchor_text(rest)
        if title_ok && len(title) > 0 {
            count += 1
            fmt.sbprintf(&sb, "%d. %s\n", count, title)

            if href := attribute_value(rest, "href"); len(href) > 0 {
                url := clean_search_url(href, allocator)
                if len(url) > 0 do fmt.sbprintf(&sb, "   URL: %s\n", url)
                delete(url)
            }

            if s_idx := strings.index(rest, "result__snippet"); s_idx >= 0 {
                snippet, snippet_ok := anchor_text(rest[s_idx:])
                if snippet_ok && len(snippet) > 0 {
                    fmt.sbprintf(&sb, "   %s\n", snippet)
                }
                delete(snippet)
            }
            strings.write_byte(&sb, '\n')
        }
        // `anchor_text` aloca o texto convertido; sem isso vazava por resultado.
        delete(title)

        // Avança para depois do </a> deste resultado.
        if close := strings.index(rest, "</a>"); close >= 0 {
            rest = rest[close + len("</a>"):]
        } else {
            break
        }
    }

    if count == 0 do return "", false
    return strings.clone(strings.to_string(sb)), true
}

// Texto do <a ...>TEXTO</a> cuja tag de abertura começa em `s`.
anchor_text :: proc(s: string) -> (text: string, ok: bool) {
    start := strings.index_byte(s, '>')
    if start < 0 do return "", false
    start += 1

    end := strings.index(s[start:], "</a>")
    if end < 0 do return "", false

    inner := s[start : start + end]
    if len(inner) == 0 do return "", false
    return html_to_text(inner), true
}

// Texto dentro do primeiro par `<tag ...>...</tag>` cuja abertura comece em `s`.
// Usado depois de posicionar `s` num marcador (ex.: "result__a"), por isso
// procura a tag de fechamento de verdade em vez de "<".
tag_text :: proc(s: string, tag: string) -> (text: string, ok: bool) {
    open_idx := strings.index(s, strings.concatenate({"<", tag}, context.temp_allocator))
    if open_idx < 0 do return "", false

    start := strings.index_byte(s[open_idx:], '>')
    if start < 0 do return "", false
    start += open_idx + 1

    closing := strings.concatenate({"</", tag, ">"}, context.temp_allocator)
    end := strings.index(s[start:], closing)
    if end < 0 do return "", false

    inner := s[start : start + end]
    if len(inner) == 0 do return "", false
    return html_to_text(inner), true
}

// Valor do primeiro atributo `name` encontrado em `s`.
attribute_value :: proc(s: string, name: string) -> string {
    needle := strings.concatenate({name, "=\""}, context.temp_allocator)
    idx := strings.index(s, needle)
    if idx < 0 do return ""
    start := idx + len(needle)
    end := strings.index_byte(s[start:], '"')
    if end < 0 do return ""
    return s[start : start + end]
}

// O DuckDuckGo embrulha URLs num redirecionador; mostra o destino real.
// Sempre devolve memória nova: quem chama é dono e deve liberar.
clean_search_url :: proc(url: string, allocator := context.allocator) -> string {
    marker := "uddg="
    idx := strings.index(url, marker)
    if idx < 0 do return strings.clone(url, allocator)

    // Sem `strings.split`: a fatia seria alocada e nunca liberada.
    encoded := url[idx + len(marker):]
    if amp := strings.index_byte(encoded, '&'); amp >= 0 {
        encoded = encoded[:amp]
    }
    return url_decode(encoded, allocator)
}

// O destrutor é dono do `data` compartilhado (as duas tools usam o mesmo
// `Web_Tool_Data`) e do array.
destroy_web_tools :: proc(tools: ^[dynamic]agnt_ports.Tool) {
    if tools == nil do return
    if len(tools^) > 0 {
        if data := cast(^Web_Tool_Data)tools[0].data; data != nil {
            if len(data.workspace_path) > 0 do delete(data.workspace_path)
            free(data)
        }
    }
    delete(tools^)
    tools^ = nil
}
