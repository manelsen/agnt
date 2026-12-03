package mcp

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"

// Handshake e catálogo de ferramentas.
//
// `server_initialize` e o `tools/list` precisam ser exclusivos (`control_lock`):
// um `initialize` concorrente com outra requisição confunde o servidor.

// Handshake: `initialize` + `notifications/initialized`.
@(private)
server_initialize :: proc(s: ^Server) -> bool {
    // Toda string aqui é clonada: o map é destruído depois e `delete` em
    // literal de string derruba o processo.
    capabilities := make(json.Object)
    client_info := make(json.Object)
    client_info[strings.clone("name")] = json.String(strings.clone("agnt"))
    client_info[strings.clone("version")] = json.String(strings.clone("0.1"))
    client_info = client_info

    params := make(json.Object)
    params[strings.clone("protocolVersion")] = json.String(strings.clone(PROTOCOL_VERSION))
    params[strings.clone("capabilities")] = json.Value(capabilities)
    params[strings.clone("clientInfo")] = json.Value(client_info)

    result, ok := server_request(s, "initialize", params)
    // Os params foram serializados: liberar agora (o map e os valores).
    value_destroy(json.Value(params))
    if !ok do return false
    value_destroy(result, s.allocator)

    note, encoded := rpc_encode_notification("notifications/initialized", nil)
    if !encoded do return false
    defer delete(note)
    return server_send_notification(s, note)
}
// Descarta a lista de tools e busca de novo. Usado na reconexão: o servidor
// pode ter subido com outra versão/allowlist.
@(private)
mcp_refresh_tools :: proc(s: ^Server) -> bool {
    for t in s.tools {
        delete(t.name, s.allocator)
        delete(t.description, s.allocator)
        delete(t.schema_json, s.allocator)
    }
    clear(&s.tools)
    return server_list_tools(s)
}
// `tools/list`, seguindo paginação por `nextCursor`.
server_list_tools :: proc(s: ^Server) -> bool {
    cursor := ""

    for {
        params: Maybe(json.Value)
        if len(cursor) > 0 do params = json.Value(cursor)

        result, ok := server_request(s, "tools/list", params)
        // `params` empresta `cursor` só durante a serialização.
        if len(cursor) > 0 {
            delete(cursor, s.allocator)
            cursor = ""
        }
        if !ok do return false

        obj, is_obj := result.(json.Object)
        if !is_obj {
            value_destroy(result, s.allocator)
            set_error(s, "resposta de tools/list sem objeto")
            return false
        }

        if tools_value, has_tools := obj["tools"]; has_tools {
            if tools, is_array := tools_value.(json.Array); is_array {
                for tool in tools {
                    if remote, remote_ok := remote_tool_from(tool, s.allocator); remote_ok {
                        append(&s.tools, remote)
                    }
                }
            }
        }

        if next_value, has_next := obj["nextCursor"]; has_next {
            if c, is_str := next_value.(json.String); is_str && len(c) > 0 {
                cursor = strings.clone(c, s.allocator)
            }
        }
        value_destroy(result, s.allocator)

        if len(cursor) == 0 do break
    }
    return true
}
// Converte um item de `tools/list` em `Remote_Tool` (tudo clonado).
@(private="file")
remote_tool_from :: proc(tool: json.Value, allocator: mem.Allocator) -> (out: Remote_Tool, ok: bool) {
    obj, is_obj := tool.(json.Object)
    if !is_obj do return {}, false

    if name_value, has_name := obj["name"]; has_name {
        if name, is_str := name_value.(json.String); is_str {
            out.name = strings.clone(name, allocator)
        }
    }
    if len(out.name) == 0 do return {}, false

    if desc_value, has_desc := obj["description"]; has_desc {
        if desc, is_str := desc_value.(json.String); is_str {
            out.description = strings.clone(desc, allocator)
        }
    }
    if len(out.description) == 0 {
        out.description = fmt.aprintf("Ferramenta remota '%s' do servidor MCP.", out.name, allocator = allocator)
    }

    // O schema é reaproveitado como texto: o provedor só repassa ao modelo.
    if schema_value, has_schema := obj["inputSchema"]; has_schema {
        if data, marshal_err := json.marshal(schema_value, allocator = allocator); marshal_err == nil {
            out.schema_json = string(data)
        }
    }
    if len(out.schema_json) == 0 {
        out.schema_json = strings.clone(`{"type":"object","properties":{}}`, allocator)
    }

    return out, true
}

// `tools/call`: devolve o texto concatenado dos blocos de conteúdo.
// Tenta reviver um servidor stdio morto. Retorna true se a reconexão deu certo.
// Limitada a uma tentativa por janela de `RECONNECT_COOLDOWN`: se o servidor
// está fora do ar de verdade, insistir a cada tool só gasta tempo.
RECONNECT_COOLDOWN :: 30 * time.Second
