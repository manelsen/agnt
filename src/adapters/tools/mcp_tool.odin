package tools

import "core:fmt"
import "core:strings"

import "../../agnt_ports"
import mcp "../mcp"

// --- Ferramentas de servidores MCP ---
//
// Cada servidor MCP vira um conjunto de `agnt_ports.Tool` comuns: para o
// modelo não há diferença entre uma ferramenta nativa e uma remota.

MCP_Tool_Data :: struct {
    server:      ^mcp.Server,
    remote_name: string, // nome no servidor (o exposto leva prefixo)
}

// Prefixo evita colisão entre servidores: "mcp__figma__get_screenshot".
mcp_prefixed_name :: proc(server: string, tool: string, allocator := context.allocator) -> string {
    sb := strings.builder_make(allocator)
    strings.write_string(&sb, "mcp__")
    // O nome vai para o JSON do provedor: só letras, dígitos e "_".
    for c in transmute([]byte)server {
        if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {
            strings.write_byte(&sb, c)
        } else {
            strings.write_byte(&sb, '_')
        }
    }
    strings.write_string(&sb, "__")
    for c in transmute([]byte)tool {
        if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-' {
            strings.write_byte(&sb, c)
        } else {
            strings.write_byte(&sb, '_')
        }
    }
    return strings.to_string(sb)
}

mcp_tool_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^MCP_Tool_Data)self
    if data == nil || data.server == nil {
        return {false, "", strings.clone("Servidor MCP indisponível.")}
    }

    text, is_error, ok := mcp.server_call_tool(data.server, data.remote_name, args_json)
    if !ok {
        reason := mcp.server_last_error(data.server)
        defer if len(reason) > 0 do delete(reason)
        if len(reason) == 0 do reason = "sem resposta do servidor"
        msg := fmt.aprintf("Falha ao chamar '%s' no servidor MCP '%s': %s", data.remote_name, data.server.name, reason)
        return {false, "", msg}
    }

    // `isError` é o modelo podendo ler o erro e se corrigir, não uma falha
    // de transporte: devolve como saída normal para não abortar o turno.
    if is_error {
        // Exclusividade do contrato: só `error` carrega a alocação; repetir o
        // mesmo texto em `output` faria o chamador liberar o mesmo ponteiro
        // duas vezes.
        return {false, "", text}
    }
    return {true, text, ""}
}

// Monta as tools de todos os servidores conectados, respeitando a allowlist.
make_mcp_tools :: proc(servers: []^mcp.Server, configs: []mcp.Server_Config) -> [dynamic]agnt_ports.Tool {
    tools := make([dynamic]agnt_ports.Tool)

    for server in servers {
        if server == nil do continue

        cfg: ^mcp.Server_Config
        for &c in configs {
            if c.name == server.name {
                cfg = &c
                break
            }
        }

        for remote in server.tools {
            if !mcp.tool_enabled(cfg, remote.name) do continue

            data := new(MCP_Tool_Data)
            data.server = server
            data.remote_name = strings.clone(remote.name)
            prefixed := mcp_prefixed_name(server.name, remote.name)

            // Cópias: `mcp_refresh_tools` pode liberar o catálogo antigo sem
            // invalidar as tools já montadas.
            append(&tools, agnt_ports.Tool {
                data = data,
                name = prefixed,
                description = strings.clone(remote.description),
                parameters_json = strings.clone(remote.schema_json),
                execute = mcp_tool_exec,
            })
        }
    }

    return tools
}

// Libera tudo que `make_mcp_tools` alocou: strings da tool, nome remoto e o
// `data` compartilhado por nenhuma outra tool (cada tool tem o seu).
destroy_mcp_tools :: proc(tools: ^[dynamic]agnt_ports.Tool) {
    if tools == nil do return
    for &tool in tools^ {
        delete(tool.name)
        delete(tool.description)
        delete(tool.parameters_json)
        if tool.data != nil {
            data := cast(^MCP_Tool_Data)tool.data
            if len(data.remote_name) > 0 do delete(data.remote_name)
            free(data)
        }
        tool = {}
    }
    delete(tools^)
    tools^ = nil
}
