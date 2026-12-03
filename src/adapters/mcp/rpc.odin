package mcp

import "core:encoding/json"
import "core:strings"
import "core:fmt"

// --- JSON-RPC 2.0 ---
//
// O MCP fala JSON-RPC 2.0 em uma linha por mensagem (transporte stdio) ou em
// eventos SSE (transporte HTTP, ainda não implementado).
//
// As mensagens são construídas com `json.marshal` e lidas com `json.unmarshal`
// em estruturas próprias: aqui o payload é pequeno e bem definido, ao contrário
// do corpo do provedor (que é montado à mão por causa do tamanho).

RPC_Version :: "2.0"

// Códigos de erro previstos pela especificação JSON-RPC.
RPC_Error_Code :: enum i64 {
    Parse_Error     = -32700,
    Invalid_Request = -32600,
    Method_NotFound = -32601,
    Invalid_Params  = -32602,
    Internal_Error  = -32603,
}

RPC_Error :: struct {
    code:    i64,
    message: string,
    data:    json.Value, // opcional
}

RPC_Request :: struct {
    jsonrpc: string,
    id:      i64,
    method:  string,
    // `json.Marshal` serializa um `Maybe` vazio como `null`, e a especificação
    // do MCP não prevê `params: null`; por isso o campo é omitido à mão.
    params:  Maybe(json.Value),
}

RPC_Response :: struct {
    jsonrpc: string,
    id:      Maybe(i64),
    result:  Maybe(json.Value),
    error:   Maybe(RPC_Error),
}

// Mensagem crua recebida: pode ser resposta, requisição do servidor ou
// notificação. O despacho é por presença dos campos.
RPC_Message :: struct {
    jsonrpc: string,
    id:      Maybe(i64),
    method:  Maybe(string),
    params:  Maybe(json.Value),
    result:  Maybe(json.Value),
    error:   Maybe(RPC_Error),
}

// Serializa uma requisição em uma única linha (stdio exige quebra de linha).
rpc_encode_request :: proc(id: i64, method: string, params: Maybe(json.Value), allocator := context.allocator) -> (line: string, ok: bool) {
    sb := strings.builder_make(allocator)
    // Nada de `sbprintf` com JSON literal: as chaves `{` são interpretadas
    // como formato pelo fmt.
    strings.write_string(&sb, `{"jsonrpc":"2.0","id":`)
    strings.write_string(&sb, fmt.tprintf("%d", id))
    strings.write_string(&sb, `,"method":`)

    method_json, method_err := json.marshal(method, allocator = allocator)
    if method_err != nil {
        strings.builder_destroy(&sb)
        return "", false
    }
    strings.write_bytes(&sb, method_json)
    delete(method_json)

    if p, has := params.?; has {
        params_json, params_err := json.marshal(p, allocator = allocator)
        if params_err != nil {
            strings.builder_destroy(&sb)
            return "", false
        }
        strings.write_string(&sb, `,"params":`)
        strings.write_bytes(&sb, params_json)
        delete(params_json)
    }

    strings.write_string(&sb, "}\n")
    return strings.to_string(sb), true
}

// Notificação: mesma coisa, sem `id`.
rpc_encode_notification :: proc(method: string, params: Maybe(json.Value), allocator := context.allocator) -> (line: string, ok: bool) {
    sb := strings.builder_make(allocator)
    strings.write_string(&sb, `{"jsonrpc":"2.0","method":`)
    method_json, err := json.marshal(method, allocator = allocator)
    if err != nil {
        strings.builder_destroy(&sb)
        return "", false
    }
    strings.write_bytes(&sb, method_json)
    delete(method_json)

    if p, has := params.?; has {
        params_json, perr := json.marshal(p, allocator = allocator)
        if perr != nil {
            strings.builder_destroy(&sb)
            return "", false
        }
        strings.write_string(&sb, `,"params":`)
        strings.write_bytes(&sb, params_json)
        delete(params_json)
    }
    strings.write_string(&sb, "}\n")
    return strings.to_string(sb), true
}

rpc_decode :: proc(line: string, allocator := context.allocator) -> (msg: RPC_Message, ok: bool) {
    // `json.unmarshal` aloca o que estiver dentro de `json.Value`; quem chama
    // é dono do resultado (`json.destroy_value` nos campos usados).
    if json.unmarshal(transmute([]byte)line, &msg, allocator = allocator) != nil do return {}, false
    return msg, true
}

// Monta uma resposta de erro (para responder requisições do servidor).
rpc_encode_error :: proc(id: Maybe(i64), code: RPC_Error_Code, message: string, allocator := context.allocator) -> string {
    sb := strings.builder_make(allocator)
    strings.write_string(&sb, `{"jsonrpc":"2.0","id":`)
    if v, has := id.?; has {
        strings.write_string(&sb, fmt.tprintf("%d", v))
    } else {
        strings.write_string(&sb, "null")
    }
    strings.write_string(&sb, `,"error":{"code":`)
    strings.write_string(&sb, fmt.tprintf("%d", i64(code)))
    strings.write_string(&sb, `,"message":`)
    msg_json, _ := json.marshal(message, allocator = allocator)
    defer delete(msg_json)
    strings.write_bytes(&sb, msg_json)
    strings.write_string(&sb, "}}\n")
    return strings.to_string(sb)
}

// Libera um `json.Value` campo a campo.
//
// `json.destroy_value` recebe o Value por valor e o `#partial switch` decide o
// caso pelo tamanho do valor; para `String` (16 bytes) ele falha em liberar.
// Destruir explicitamente o conteúdo do objeto/array evita o vazamento.
value_destroy :: proc(value: json.Value, allocator := context.allocator) {
    #partial switch v in value {
    case json.Object:
        for key, elem in v {
            delete(key, allocator)
            value_destroy(elem, allocator)
        }
        delete(v)
    case json.Array:
        for elem in v do value_destroy(elem, allocator)
        delete(v)
    case json.String:
        delete(v, allocator)
    }
}

// Libera o que `rpc_decode` alocou (método, mensagem de erro e valores).
rpc_message_destroy :: proc(msg: ^RPC_Message, allocator := context.allocator) {
    if len(msg.jsonrpc) > 0 do delete(msg.jsonrpc, allocator)
    if m, has := msg.method.?; has do delete(m, allocator)
    if e, has := msg.error.?; has {
        if len(e.message) > 0 do delete(e.message, allocator)
        if d := e.data; d != nil do value_destroy(d, allocator)
    }
    if r, has := msg.result.?; has do value_destroy(r, allocator)
    if p, has := msg.params.?; has do value_destroy(p, allocator)
}

// Extrai o texto de um resultado de `tools/call`: MCP devolve
// `{ "content": [ {"type":"text","text":"..."} ], "isError": bool }`.
MCP_Content :: struct {
    type: string,
    text: string,
}

MCP_Call_Result :: struct {
    content: []MCP_Content,
    isError: bool,
}

// Concatena todos os blocos de texto do resultado.
extract_call_text :: proc(value: json.Value, allocator := context.allocator) -> (text: string, is_error: bool, ok: bool) {
    sb := strings.builder_make(allocator)
    defer strings.builder_destroy(&sb)

    found := false
    if obj, is_obj := value.(json.Object); is_obj {
        if err_v, has_err := obj["isError"]; has_err {
            if b, is_bool := err_v.(json.Boolean); is_bool do is_error = bool(b)
        }
        if content_v, has_content := obj["content"]; has_content {
            if arr, is_arr := content_v.(json.Array); is_arr {
                first := true
                for block in arr {
                    block_obj, block_ok := block.(json.Object)
                    if !block_ok do continue
                    text_v, has_text := block_obj["text"]
                    if !has_text do continue
                    s, is_str := text_v.(json.String)
                    if !is_str do continue
                    if !first do strings.write_byte(&sb, '\n')
                    first = false
                    strings.write_string(&sb, s)
                    found = true
                }
            }
        }
    }

    if !found do return "", is_error, false
    return strings.clone(strings.to_string(sb), allocator), is_error, true
}
