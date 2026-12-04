package tools

import "../../agnt_ports"
import "../../agnt_util"
import "../../config"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

// Egresso mediado (nível 1) e tool `run_net` (nível 2).
//
// O shell continua sem rede: esta tool roda no processo hospedeiro e aplica a
// política antes de qualquer socket. A credencial nunca entra no argumento do
// modelo; ela vem de `net_auth.json` (fora do workspace) e é injetada no
// header depois da checagem de host.
//
// Sem `AGNT_NET_ALLOW`, `run_net` fica desligada. A lista é uma allowlist
// explícita: `api.example.com,*.example.org`.

Net_Config :: struct {
    allowed:    []string,
    methods:    []string,
    max_bytes:  int,
    timeout:    time.Duration,
    auth_path:  string,
}

Net_Tool_Data :: struct {
    workspace_path: string,
    config: Net_Config,
}

NET_DEFAULT_MAX_BYTES :: 2 * 1024 * 1024
NET_DEFAULT_TIMEOUT :: 30 * time.Second
NET_MAX_REQUEST_BODY :: 1024 * 1024
NET_MAX_RESPONSE_PREVIEW :: 8000

@(private)
net_trim_lower :: proc(s: string) -> string {
    return strings.to_lower(strings.trim_space(s), context.temp_allocator)
}

net_host_matches :: proc(pattern, host: string) -> bool {
    p := strings.to_lower(strings.trim_space(pattern), context.temp_allocator)
    h := strings.to_lower(strings.trim_space(host), context.temp_allocator)
    if len(p) == 0 || len(h) == 0 do return false
    if p == "*" do return true
    if strings.has_prefix(p, "*.") {
        suffix := p[1:] // ".example.com"
        return h == p[2:] || strings.has_suffix(h, suffix)
    }
    return p == h
}

net_host_allowed :: proc(allowed: []string, host: string) -> bool {
    for p in allowed {
        if net_host_matches(p, host) do return true
    }
    return false
}

// A allowlist do operador também governa o `web_fetch` quando existe. Sem a
// variável, o comportamento histórico (web pública) é preservado.
net_env_allows :: proc(host: string) -> bool {
    raw, ok := config.get_env_clone("AGNT_NET_ALLOW", context.temp_allocator)
    if !ok || len(strings.trim_space(raw)) == 0 do return true
    parts := strings.split(raw, ",", context.temp_allocator)
    for part in parts {
        if net_host_matches(part, host) do return true
    }
    return false
}

@(private)
net_parse_list :: proc(raw: string) -> []string {
    out := make([dynamic]string, 0, 4, context.allocator)
    for part in strings.split(raw, ",", context.temp_allocator) {
        v := strings.trim_space(part)
        if len(v) > 0 do append(&out, strings.clone(v))
    }
    return out[:]
}

@(private)
net_methods_from_env :: proc() -> []string {
    raw, ok := config.get_env_clone("AGNT_NET_METHODS", context.temp_allocator)
    if !ok || len(strings.trim_space(raw)) == 0 {
        return net_parse_list("GET,HEAD,POST")
    }
    return net_parse_list(raw)
}

@(private)
net_allowed_method :: proc(methods: []string, method: string) -> bool {
    m := strings.to_upper(strings.trim_space(method), context.temp_allocator)
    for allowed in methods {
        if strings.equal_fold(allowed, m) do return true
    }
    return false
}

@(private)
net_config_from_env :: proc(config_path: string) -> Net_Config {
    allowed: []string
    if raw, ok := config.get_env_clone("AGNT_NET_ALLOW", context.temp_allocator); ok {
        allowed = net_parse_list(raw)
    }

    max_bytes := NET_DEFAULT_MAX_BYTES
    if raw, ok := config.get_env_clone("AGNT_NET_MAX_BYTES", context.temp_allocator); ok {
        if v, parsed := strconv.parse_int(strings.trim_space(raw)); parsed && v > 0 {
            max_bytes = int(v)
            if max_bytes > agnt_util.Http_Max_Body do max_bytes = agnt_util.Http_Max_Body
        } else {
            fmt.printf("[Net] AGNT_NET_MAX_BYTES=%q inválido; usando %d.\n", raw, max_bytes)
        }
    }

    timeout := NET_DEFAULT_TIMEOUT
    if raw, ok := config.get_env_clone("AGNT_NET_TIMEOUT", context.temp_allocator); ok {
        if v, parsed := strconv.parse_int(strings.trim_space(raw)); parsed && v > 0 && v <= 600 {
            timeout = time.Duration(v) * time.Second
        }
    }

    auth_path: string
    if raw, ok := config.get_env_clone("AGNT_NET_AUTH_FILE", context.temp_allocator); ok && len(strings.trim_space(raw)) > 0 {
        auth_path = strings.clone(strings.trim_space(raw))
    } else if len(config_path) > 0 {
        auth_path, _ = filepath.join({config_path, "net_auth.json"}, context.allocator)
    }

    return Net_Config {
        allowed = allowed,
        methods = net_methods_from_env(),
        max_bytes = max_bytes,
        timeout = timeout,
        auth_path = auth_path,
    }
}

net_auth_headers :: proc(auth_path, host: string) -> [dynamic]agnt_util.Header {
    headers := make([dynamic]agnt_util.Header)
    if len(auth_path) == 0 || !os.exists(auth_path) do return headers

    data, read_err := os.read_entire_file(auth_path, context.allocator)
    if read_err != nil {
        fmt.printf("[Net] não consegui ler auth file: %v\n", read_err)
        return headers
    }
    defer delete(data)

    root, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.allocator)
    if parse_err != nil {
        fmt.println("[Net] auth file inválido; seguindo sem credencial.")
        return headers
    }
    defer json.destroy_value(root, context.allocator)

    obj, is_obj := root.(json.Object)
    if !is_obj do return headers

    for key, value in obj {
        if !strings.equal_fold(key, host) do continue
        hdrs, is_hdrs := value.(json.Object)
        if !is_hdrs do continue
        for name, header_value in hdrs {
            value_str, is_str := header_value.(json.String)
            if !is_str do continue
            lower := strings.to_lower(name, context.temp_allocator)
            if lower == "host" || lower == "content-length" || lower == "connection" do continue
            append(&headers, agnt_util.Header{
                name = strings.clone(name, context.allocator),
                value = strings.clone(string(value_str), context.allocator),
            })
        }
    }
    return headers
}

@(private)
net_response_header :: proc(headers: []agnt_util.Header, name: string) -> string {
    for h in headers {
        if strings.equal_fold(h.name, name) do return h.value
    }
    return ""
}

@(private)
net_is_text :: proc(content_type: string, body: []byte) -> bool {
    ct := strings.to_lower(content_type, context.temp_allocator)
    if strings.has_prefix(ct, "text/") ||
       strings.contains(ct, "json") ||
       strings.contains(ct, "xml") ||
       strings.contains(ct, "javascript") ||
       strings.contains(ct, "x-www-form-urlencoded") {
        return true
    }
    // Sem Content-Type: aceita se não houver NUL e a maioria for imprimível.
    if len(body) == 0 do return true
    for b in body {
        if b == 0 do return false
        if b < 7 || (b > 13 && b < 32) do return false
    }
    return true
}

@(private)
net_extension :: proc(content_type: string, text: bool) -> string {
    ct := strings.to_lower(content_type, context.temp_allocator)
    if strings.contains(ct, "json") do return ".json"
    if strings.contains(ct, "html") do return ".html"
    if strings.contains(ct, "xml") do return ".xml"
    if strings.contains(ct, "javascript") do return ".js"
    if strings.has_prefix(ct, "text/") do return ".txt"
    return text ? ".txt" : ".bin"
}

run_net_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Net_Tool_Data)self
    if data == nil do return {false, "", strings.clone("run_net sem configuração")}
    if len(data.config.allowed) == 0 {
        return {false, "", strings.clone("run_net desabilitada: configure AGNT_NET_ALLOW")}
    }

    args := agnt_util.args_parse(args_json)
    defer agnt_util.args_destroy(&args)
    if !args.ok do return {false, "", strings.clone("Argumentos inválidos")}

    url := agnt_util.args_string(&args, "url")
    method := agnt_util.args_string(&args, "method")
    if len(method) == 0 do method = "GET"
    method_upper := strings.to_upper(strings.trim_space(method), context.temp_allocator)
    if !net_allowed_method(data.config.methods, method_upper) {
        return {false, "", fmt.aprintf("Método %s não permitido", method_upper)}
    }

    parsed, url_ok := agnt_util.url_parse(url)
    if !url_ok do return {false, "", strings.clone("URL inválida: use http:// ou https://")}
    host := strings.clone(parsed.host, context.allocator)
    defer delete(host)
    agnt_util.url_destroy(&parsed)

    if host_is_local(host) {
        return {false, "", strings.clone("URL local/privada não permitida (SSRF)")}
    }
    if !net_host_allowed(data.config.allowed, host) {
        return {false, "", fmt.aprintf("Host não permitido pela AGNT_NET_ALLOW: %s", host)}
    }

    body := agnt_util.args_string(&args, "body")
    if len(body) > NET_MAX_REQUEST_BODY {
        return {false, "", fmt.aprintf("Corpo da requisição maior que %d KB", NET_MAX_REQUEST_BODY / 1024)}
    }
    request_content_type := agnt_util.args_string(&args, "content_type")
    if len(body) > 0 && len(request_content_type) == 0 {
        // Caso comum de API JSON; quem precisa de outro tipo informa.
        trimmed_body := strings.trim_space(body)
        request_content_type = (strings.has_prefix(trimmed_body, "{") || strings.has_prefix(trimmed_body, "[")) ? "application/json" : "text/plain"
    }

    timeout := data.config.timeout
    if secs := agnt_util.args_int(&args, "timeout_seconds"); secs > 0 && secs <= 600 {
        timeout = time.Duration(secs) * time.Second
    }

    headers := net_auth_headers(data.config.auth_path, host)
    if len(request_content_type) > 0 && len(net_response_header(headers[:], "content-type")) == 0 {
        append(&headers, agnt_util.Header{
            name = strings.clone("Content-Type", context.allocator),
            value = strings.clone(request_content_type, context.allocator),
        })
    }
    defer agnt_util.headers_destroy(&headers)

    resp, http_err := agnt_util.http_do({
        method  = method_upper,
        url     = url,
        body    = body,
        timeout = timeout,
        headers = headers[:],
    }, { no_redirect = true })
    defer agnt_util.http_response_destroy(&resp)

    if http_err != .None {
        return {false, "", fmt.aprintf("Falha de rede: %v", http_err)}
    }
    if len(resp.body) > data.config.max_bytes {
        return {false, "", fmt.aprintf("Resposta maior que o teto de %d bytes", data.config.max_bytes)}
    }

    content_type := net_response_header(resp.headers, "content-type")
    text := net_is_text(content_type, resp.body)
    ext := net_extension(content_type, text)

    filename := fmt.tprintf("net_%d%s", time.now()._nsec, ext)
    downloads_dir, _ := filepath.join({data.workspace_path, "downloads"}, context.allocator)
    defer delete(downloads_dir)
    _ = os.make_directory_all(downloads_dir)
    full_path, _ := filepath.join({downloads_dir, filename}, context.allocator)
    defer delete(full_path)
    if write_err := os.write_entire_file(full_path, resp.body); write_err != nil {
        return {false, "", fmt.aprintf("Falha ao salvar resposta: %v", write_err)}
    }

    preview := ""
    preview_owned: string
    if text {
        raw := string(resp.body)
        head := strings.to_lower(raw[:min(len(raw), 200)], context.temp_allocator)
        if strings.contains(head, "<html") {
            preview_owned = html_to_text(raw)
            raw = preview_owned
        }
        if len(raw) > NET_MAX_RESPONSE_PREVIEW do raw = raw[:NET_MAX_RESPONSE_PREVIEW]
        preview = raw
    } else {
        preview = "[corpo binário salvo; use read_file ou outra tool para processar]"
    }

    out := fmt.aprintf(
        "HTTP %d\ncontent-type: %s\nbytes: %d\ncaminho: downloads/%s\n\n--- BODY ---\n%s",
        resp.status, content_type, len(resp.body), filename, preview)
    if len(preview_owned) > 0 do delete(preview_owned)
    return {true, out, ""}
}

make_net_tools :: proc(workspace_path, config_path: string) -> [dynamic]agnt_ports.Tool {
    tools := make([dynamic]agnt_ports.Tool)
    data := new(Net_Tool_Data)
    data.workspace_path = strings.clone(workspace_path)
    data.config = net_config_from_env(config_path)

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "run_net",
        description = "Faz uma requisição HTTP(S) mediada por allowlist (AGNT_NET_ALLOW). GET/HEAD/POST por padrão; credenciais vêm de net_auth.json, nunca do argumento.",
        parameters_json = `{"type": "object", "properties": {"url": {"type": "string"}, "method": {"type": "string", "description": "GET, HEAD, POST, PUT, PATCH ou DELETE conforme AGNT_NET_METHODS"}, "body": {"type": "string"}, "content_type": {"type": "string"}, "timeout_seconds": {"type": "integer"}}, "required": ["url"]}`,
        execute = run_net_exec,
    })
    return tools
}

destroy_net_tools :: proc(tools: ^[dynamic]agnt_ports.Tool) {
    if tools == nil do return
    if len(tools^) > 0 {
        if data := cast(^Net_Tool_Data)tools[0].data; data != nil {
            delete(data.workspace_path)
            for p in data.config.allowed do delete(p)
            delete(data.config.allowed)
            for m in data.config.methods do delete(m)
            delete(data.config.methods)
            delete(data.config.auth_path)
            free(data)
        }
    }
    delete(tools^)
    tools^ = nil
}
