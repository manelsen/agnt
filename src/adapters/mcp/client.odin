package mcp

import "core:encoding/json"
import "core:strings"

// Chamada de tool: o que o agente usa de fato. O resto do pacote é o
// encanamento que sustenta essa chamada — ver os arquivos por camada.
//
// camada de transporte  stdio.odin / rpc_call.odin
// camada de estado      health.odin
//
// Ver o cabeçalho de cada um.

server_call_tool :: proc(s: ^Server, tool_name: string, args_json: string) -> (text: string, is_error: bool, ok: bool) {
    // `arguments` precisa ser objeto JSON; se o modelo mandou lixo, envia {}.
    arg_object := make(json.Object)
    arguments := json.Value(arg_object)
    parsed: json.Value
    if json.unmarshal(transmute([]byte)args_json, &parsed) == nil {
        if _, is_obj := parsed.(json.Object); is_obj {
            // O mapa vazio de fallback não vai mais ser usado: libera antes
            // de adotar o objeto parseado.
            delete(arg_object)
            arguments = parsed
        } else {
            value_destroy(parsed)
        }
    }

    params := make(json.Object)
    params[strings.clone("name")] = json.String(strings.clone(tool_name))
    params[strings.clone("arguments")] = arguments

    result, call_ok := server_request(s, "tools/call", params)

    // Servidor caiu: uma tentativa de reconexão antes de devolver erro. As
    // outras tools do turno seguem funcionando normalmente.
    if !call_ok && s.dead && server_reconnect(s) {
        result, call_ok = server_request(s, "tools/call", params)
    }

    if !call_ok {
        value_destroy(json.Value(params))
        return "", false, false
    }

    body, failed, has_text := extract_call_text(result)
    value_destroy(result, s.allocator)
    // `params["arguments"]` pode ser o `parsed` do modelo ou o objeto vazio.
    value_destroy(json.Value(params))

    if !has_text do return "", failed, false
    return body, failed, true
}

// --- Proteção contra SIGPIPE ---
