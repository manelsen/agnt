package tests

import "core:testing"
import "core:strings"
import "core:fmt"
import "core:encoding/json"

import "core:os"
import mcp "../src/adapters/mcp"
import tools "../src/adapters/tools"

@(test)
test_rpc_encode_request :: proc(t: ^testing.T) {
    line, ok := mcp.rpc_encode_request(7, "tools/list", nil)
    defer delete(line)
    testing.expect(t, ok)
    testing.expect(t, strings.has_suffix(line, "\n"), "stdio exige uma linha por mensagem")
    testing.expect(t, strings.contains(line, `"jsonrpc":"2.0"`), fmt.tprintf("linha: %s", line))
    testing.expect(t, strings.contains(line, `"id":7`), fmt.tprintf("linha: %s", line))
    testing.expect(t, strings.contains(line, `"method":"tools/list"`), fmt.tprintf("linha: %s", line))
    testing.expect(t, !strings.contains(line, `"params"`), fmt.tprintf("params ausente não deve aparecer -> %s", line))
}

@(test)
test_rpc_encode_notification_sem_id :: proc(t: ^testing.T) {
    line, ok := mcp.rpc_encode_notification("notifications/initialized", nil)
    defer delete(line)
    testing.expect(t, ok)
    testing.expect(t, !strings.contains(line, `"id"`), "notificação não tem id")
    testing.expect(t, strings.contains(line, "notifications/initialized"))
}

@(test)
test_rpc_decode_response :: proc(t: ^testing.T) {
    msg, ok := mcp.rpc_decode(`{"jsonrpc":"2.0","id":3,"result":{"protocolVersion":"2025-06-18","capabilities":{}}}`)
    testing.expect(t, ok)
    testing.expect_value(t, msg.id.?, i64(3))
    testing.expect(t, msg.method == nil, "resposta não tem method")

    result, has := msg.result.?
    testing.expect(t, has)
    obj, is_obj := result.(json.Object)
    testing.expect(t, is_obj)
    if is_obj {
        version, _ := obj["protocolVersion"]
        testing.expect_value(t, version.(json.String), "2025-06-18")
    }
}

@(test)
test_rpc_decode_error :: proc(t: ^testing.T) {
    msg, ok := mcp.rpc_decode(`{"jsonrpc":"2.0","id":4,"error":{"code":-32601,"message":"Method not found"}}`)
    testing.expect(t, ok)

    err, has := msg.error.?
    testing.expect(t, has)
    testing.expect_value(t, err.code, i64(-32601))
    testing.expect_value(t, err.message, "Method not found")
}

@(test)
test_rpc_decode_invalido :: proc(t: ^testing.T) {
    _, ok := mcp.rpc_decode(`isto não é json`)
    testing.expect(t, !ok)
}

@(test)
test_rpc_encode_error :: proc(t: ^testing.T) {
    line := mcp.rpc_encode_error(9, .Method_NotFound, "sem essa tool")
    defer delete(line)
    testing.expect(t, strings.contains(line, `"id":9`), fmt.tprintf("linha: %s", line))
    testing.expect(t, strings.contains(line, "-32601"), fmt.tprintf("linha: %s", line))
}

MCP_CALL_JSON :: `{"content":[{"type":"text","text":"primeira linha"},{"type":"text","text":"segunda"}],"isError":false}`

@(test)
test_extract_call_text :: proc(t: ^testing.T) {
    value: json.Value
    defer mcp.value_destroy(value)
    payload := MCP_CALL_JSON
    testing.expect(t, json.unmarshal(transmute([]byte)payload, &value) == nil)

    text, is_error, ok := mcp.extract_call_text(value)
    defer delete(text)
    testing.expect(t, ok)
    testing.expect(t, !is_error)
    testing.expect_value(t, text, "primeira linha\nsegunda")
}

@(test)
test_extract_call_text_error :: proc(t: ^testing.T) {
    value: json.Value
    defer mcp.value_destroy(value)
    payload := `{"content":[{"type":"text","text":"falhou feio"}],"isError":true}`
    testing.expect(t, json.unmarshal(transmute([]byte)payload, &value) == nil)

    text, is_error, ok := mcp.extract_call_text(value)
    defer delete(text)
    testing.expect(t, ok)
    testing.expect(t, is_error)
    testing.expect_value(t, text, "falhou feio")
}

@(test)
test_extract_call_text_vazio :: proc(t: ^testing.T) {
    value: json.Value
    defer mcp.value_destroy(value)
    empty := `{"content":[]}`
    testing.expect(t, json.unmarshal(transmute([]byte)empty, &value) == nil)

    text, _, ok := mcp.extract_call_text(value)
    defer delete(text)
    testing.expect(t, !ok, "sem blocos de texto não há resultado")
}

@(test)
test_mcp_config_allowlist :: proc(t: ^testing.T) {
    cfg := mcp.Server_Config {
        name = "srv",
        enabled_tools = []string{"a", "b"},
    }
    testing.expect(t, mcp.tool_enabled(&cfg, "a"))
    testing.expect(t, mcp.tool_enabled(&cfg, "b"))
    testing.expect(t, !mcp.tool_enabled(&cfg, "c"))

    // Sem allowlist, tudo passa.
    open_cfg := mcp.Server_Config{ name = "srv2" }
    testing.expect(t, mcp.tool_enabled(&open_cfg, "qualquer"))

    // Config ausente (server sem entrada) não filtra nada.
    testing.expect(t, mcp.tool_enabled(nil, "x"))
}

@(test)
test_mcp_config_arquivo_inexistente :: proc(t: ^testing.T) {
    set, ok := mcp.load_config("/tmp/definitivamente_nao_existe_mcp.json")
    defer mcp.server_config_destroy(&set)
    testing.expect(t, ok, "arquivo ausente não é erro")
    testing.expect_value(t, len(set.servers), 0)
}

MCP_CONFIG_JSON :: `{
  "servers": {
    "alpha": {"command": ["npx", "srv-a"], "enabled_tools": ["t1", "t2"]},
    "beta":  {"command": ["python3", "b.py"]}
  }
}`

@(test)
test_mcp_config_carrega_servidores :: proc(t: ^testing.T) {
    path := "/tmp/agnt_test_mcp.json"
    config_text := MCP_CONFIG_JSON
    testing.expect(t, os.write_entire_file(path, config_text) == nil)
    defer os.remove(path)

    set, ok := mcp.load_config(path)
    defer mcp.server_config_destroy(&set)
    testing.expect(t, ok)
    testing.expect_value(t, len(set.servers), 2)

    for &cfg in set.servers {
        if cfg.name == "alpha" {
            testing.expect_value(t, len(cfg.command), 2)
            testing.expect_value(t, cfg.command[1], "srv-a")
            testing.expect(t, mcp.tool_enabled(&cfg, "t1"))
            testing.expect(t, !mcp.tool_enabled(&cfg, "t3"))
        }
        if cfg.name == "beta" {
            testing.expect_value(t, len(cfg.enabled_tools), 0)
        }
    }
}

@(test)
test_mcp_config_json_invalido :: proc(t: ^testing.T) {
    path := "/tmp/agnt_test_mcp_bad.json"
    broken := `{"servers": `
    testing.expect(t, os.write_entire_file(path, broken) == nil)
    defer os.remove(path)

    _, ok := mcp.load_config(path)
    testing.expect(t, !ok, "JSON inválido deve ser reportado")
}

@(test)
test_mcp_nome_prefixado :: proc(t: ^testing.T) {
    name := tools.mcp_prefixed_name("google-workspace", "calendar.list_events")
    defer delete(name)
    testing.expect_value(t, name, "mcp__google_workspace__calendar_list_events")
}

@(test)
test_mcp_config_url_http :: proc(t: ^testing.T) {
    path := "/tmp/agnt_test_mcp_http.json"
    config_text := `{
      "servers": {
        "figma": {"url": "http://127.0.0.1:3845/mcp"},
        "remoto": {"url": "https://exemplo/mcp", "bearer": "tok-123", "enabled_tools": ["a"]},
        "local": {"command": ["npx", "srv"]},
        "vazio": {},
        "ambiguo": {"command": ["x"], "url": "https://y/mcp"}
      }
    }`
    testing.expect(t, os.write_entire_file(path, config_text) == nil)
    defer os.remove(path)

    set, ok := mcp.load_config(path)
    defer mcp.server_config_destroy(&set)
    testing.expect(t, ok)
    // 'vazio' (sem transporte) e 'ambiguo' (dois transportes) são descartados.
    testing.expect_value(t, len(set.servers), 3)

    for &cfg in set.servers {
        switch cfg.name {
        case "figma":
            testing.expect_value(t, cfg.url, "http://127.0.0.1:3845/mcp")
            testing.expect_value(t, len(cfg.command), 0)
            testing.expect_value(t, cfg.bearer, "")
        case "remoto":
            testing.expect_value(t, cfg.bearer, "tok-123")
            testing.expect(t, mcp.tool_enabled(&cfg, "a"))
            testing.expect(t, !mcp.tool_enabled(&cfg, "b"))
        case "local":
            testing.expect_value(t, cfg.url, "")
            testing.expect_value(t, len(cfg.command), 2)
        case:
            testing.expect(t, false, fmt.tprintf("servidor inesperado: %s", cfg.name))
        }
    }
}

@(test)
test_mcp_sse_eventos :: proc(t: ^testing.T) {
    body := "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\n" +
            "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}\n\n" +
            "\n"

    events, ok := mcp.sse_data_events(body)
    testing.expect(t, ok, "deveria extrair dois eventos")
    testing.expect_value(t, len(events), 2)
    if len(events) == 2 {
        testing.expect(t, strings.contains(events[0], "notifications/progress"))
        testing.expect(t, strings.contains(events[1], "\"id\":7"))
    }
    for e in events do delete(e)
    delete(events)

    none, ok2 := mcp.sse_data_events("texto qualquer sem data")
    testing.expect(t, !ok2)
    testing.expect_value(t, len(none), 0)
}

@(test)
test_mcp_http_servidor_inexistente :: proc(t: ^testing.T) {
    server, ok := mcp.server_start_http("morto", "http://127.0.0.1:3998/mcp")
    testing.expect(t, !ok, "porta fechada não pode conectar")
    testing.expect(t, server == nil)

    _, vazio := mcp.server_start_http("sem-url", "")
    testing.expect(t, !vazio, "url vazia não pode conectar")
}
