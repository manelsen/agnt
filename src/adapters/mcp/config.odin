package mcp

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Formato do arquivo `~/.agnt/config/mcp.json`:
//
// {
//   "servers": {
//     "workspace": {
//       "command": ["npx", "-y", "@modelcontextprotocol/server-filesystem", "/tmp"],
//       "enabled_tools": ["read_file", "list_directory"]
//     }
//   }
// }
//
// `enabled_tools` é opcional; quando presente, só essas ferramentas ficam
// visíveis para o modelo. Isso importa de verdade: um servidor do Google
// Workspace expõe 120 tools, e mandar todos os schemas estoura o contexto.

Server_Config :: struct {
    name:          string,
    command:       []string, // transporte stdio
    url:           string,   // transporte Streamable HTTP
    bearer:        string,   // token opcional para o transporte HTTP
    oauth:             bool,  // autoriza via OAuth 2.1 quando o servidor exige
    oauth_client_id:   string, // client pré-registrado (quando não há DCR)
    oauth_client_secret: string,
    enabled_tools: []string,
}

Server_Config_Set :: struct {
    servers: []Server_Config,
}

server_config_destroy :: proc(set: ^Server_Config_Set) {
    for &s in set.servers {
        delete(s.name)
        if len(s.url) > 0 do delete(s.url)
        if len(s.bearer) > 0 do delete(s.bearer)
        if len(s.oauth_client_id) > 0 do delete(s.oauth_client_id)
        if len(s.oauth_client_secret) > 0 do delete(s.oauth_client_secret)
        for cmd in s.command do delete(cmd)
        delete(s.command)
        for tool in s.enabled_tools do delete(tool)
        delete(s.enabled_tools)
    }
    delete(set.servers)
}

// Caminho padrão do arquivo de configuração.
default_config_path :: proc(allocator := context.allocator) -> string {
    // `AGNT_HOME` manda, como no resto do agente (RFC 002 §2.3). Antes este
    // caminho ignorava `AGNT_HOME` e pegava `mcp.json` de `$HOME` mesmo quando
    // o agente rodava com estado em outro diretório — um agente configurado
    // para `/var/lib/agnt` lia a configuração de MCP do usuário, silenciosamente.
    if root, has := os.lookup_env("AGNT_HOME", allocator); has && len(root) > 0 {
        path, _ := filepath.join({root, "config", "mcp.json"}, allocator)
        return path
    }
    home, _ := os.user_home_dir(allocator)
    defer delete(home)
    path, _ := filepath.join({home, ".agnt", "config", "mcp.json"}, allocator)
    return path
}

// Lê e valida o arquivo. Arquivo ausente não é erro: devolve conjunto vazio.
//
// O arquivo é percorrido à mão (`json.parse` + inspeção do `Value`) em vez de
// `json.unmarshal` em `map[string]...`: assim cada string tem dono explícito e
// nada vaza, mesmo com configuração malformada.
load_config :: proc(path: string) -> (set: Server_Config_Set, ok: bool) {
    data, read_err := os.read_entire_file(path, context.allocator)
    if read_err != nil {
        // Ausência é o caso normal (nenhum servidor configurado).
        return {}, true
    }
    defer delete(data)

    root, parse_err := json.parse(data)
    if parse_err != nil {
        fmt.printf("[MCP] mcp.json inválido: %v\n", parse_err)
        return {}, false
    }
    defer value_destroy(root)

    root_obj, is_obj := root.(json.Object)
    if !is_obj {
        fmt.println("[MCP] mcp.json inválido: raiz não é um objeto")
        return {}, false
    }

    servers_value, has_servers := root_obj["servers"]
    if !has_servers do return {}, true // arquivo vazio de servidores

    servers_obj, servers_ok := servers_value.(json.Object)
    if !servers_ok {
        fmt.println("[MCP] mcp.json inválido: 'servers' não é um objeto")
        return {}, false
    }

    servers := make([dynamic]Server_Config)
    for name, server_value in servers_obj {
        server_obj, srv_ok := server_value.(json.Object)
        if !srv_ok {
            fmt.printf("[MCP] servidor '%s' ignorado: entrada não é objeto\n", name)
            continue
        }

        command := read_string_array(server_obj["command"])
        url := read_string(server_obj["url"])

        // Exatamente um dos dois transportes precisa estar declarado.
        if len(command) == 0 && len(url) == 0 {
            fmt.printf("[MCP] servidor '%s' ignorado: declare 'command' (stdio) ou 'url' (HTTP)\n", name)
            delete_string_array(command)
            delete(url)
            continue
        }
        if len(command) > 0 && len(url) > 0 {
            fmt.printf("[MCP] servidor '%s' ignorado: use 'command' OU 'url', não os dois\n", name)
            delete_string_array(command)
            delete(url)
            continue
        }

        cfg := Server_Config {
            name          = strings.clone(name),
            command       = command,
            url           = url,
            bearer        = read_string(server_obj["bearer"]),
            oauth         = read_bool(server_obj["oauth"]),
            oauth_client_id = read_string(server_obj["oauth_client_id"]),
            oauth_client_secret = read_string(server_obj["oauth_client_secret"]),
            enabled_tools = read_string_array(server_obj["enabled_tools"]),
        }
        append(&servers, cfg)
    }

    // Ordena por nome para a inicialização ser previsível.
    for i in 1 ..< len(servers) {
        for j := i; j > 0 && servers[j].name < servers[j - 1].name; j -= 1 {
            servers[j], servers[j - 1] = servers[j - 1], servers[j]
        }
    }

    set.servers = servers[:]
    return set, true
}

// Lê um booleano (falso se o valor não for booleano).
read_bool :: proc(value: json.Value) -> bool {
    #partial switch v in value {
    case json.Boolean:
        return bool(v)
    }
    return false
}

// Copia uma string de um `Value` (vazio se não for string).
read_string :: proc(value: json.Value) -> string {
    if s, is_str := value.(json.String); is_str do return strings.clone(s)
    return ""
}

// Copia o conteúdo de um `json.Array` de strings. Devolve vazio se o valor
// não for array.
read_string_array :: proc(value: json.Value) -> []string {
    arr, is_arr := value.(json.Array)
    if !is_arr do return nil

    out := make([dynamic]string)
    for item in arr {
        if s, is_str := item.(json.String); is_str {
            append(&out, strings.clone(s))
        }
    }
    return out[:]
}

delete_string_array :: proc(items: []string) {
    for item in items do delete(item)
    delete(items)
}

// A ferramenta está liberada pela allowlist? Lista vazia = todas.
tool_enabled :: proc(cfg: ^Server_Config, tool_name: string) -> bool {
    if cfg == nil || len(cfg.enabled_tools) == 0 do return true
    for enabled in cfg.enabled_tools {
        if enabled == tool_name do return true
    }
    return false
}
