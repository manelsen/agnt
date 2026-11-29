package tests

import "core:testing"
import "core:strings"
import "core:fmt"

import mcp "../src/adapters/mcp"

FAKE_CMD := []string{"python3", "/tmp/fake_mcp.py"}

fake_server_available :: proc() -> bool {
    return true // o comando é verificado no próprio start
}

@(test)
test_mcp_integration_handshake_e_lista :: proc(t: ^testing.T) {
    if !fake_server_available() do return

    server, ok := mcp.server_start("fake", FAKE_CMD)
    testing.expect(t, ok, "servidor falso deveria subir e completar o handshake")
    if !ok do return
    defer mcp.server_destroy(server)

    testing.expect(t, mcp.server_list_tools(server), "tools/list deveria funcionar")
    testing.expect_value(t, len(server.tools), 3)

    if len(server.tools) == 3 {
        testing.expect_value(t, server.tools[0].name, "echo")
        testing.expect(t, strings.contains(server.tools[0].schema_json, `"text"`),
            fmt.tprintf("schema: %s", server.tools[0].schema_json))
        testing.expect(t, len(server.tools[0].description) > 0)
    }
}

@(test)
test_mcp_integration_call :: proc(t: ^testing.T) {
    server, ok := mcp.server_start("fake", FAKE_CMD)
    if !ok {
        testing.expect(t, false, "servidor falso deveria subir")
        return
    }
    defer mcp.server_destroy(server)

    text, is_error, call_ok := mcp.server_call_tool(server, "echo", `{"text":"olá"} `)
    defer delete(text)
    testing.expect(t, call_ok)
    testing.expect(t, !is_error)
    testing.expect_value(t, text, "echo: olá")

    sum_text, sum_err, sum_ok := mcp.server_call_tool(server, "add", `{"a":2,"b":3}`)
    defer delete(sum_text)
    testing.expect(t, sum_ok)
    testing.expect(t, !sum_err)
    testing.expect_value(t, sum_text, "soma=5")
}

@(test)
test_mcp_integration_tool_error :: proc(t: ^testing.T) {
    server, ok := mcp.server_start("fake", FAKE_CMD)
    if !ok {
        testing.expect(t, false, "servidor falso deveria subir")
        return
    }
    defer mcp.server_destroy(server)

    // `isError: true` não é falha de transporte: o texto chega ao modelo.
    text, is_error, call_ok := mcp.server_call_tool(server, "boom", `{}`)
    defer delete(text)
    testing.expect(t, call_ok)
    testing.expect(t, is_error)
    testing.expect_value(t, text, "explodiu de propósito")

    // Erro JSON-RPC da ferramenta inexistente é falha de chamada.
    _, _, missing_ok := mcp.server_call_tool(server, "nao_existe", `{}`)
    testing.expect(t, !missing_ok)
    testing.expect(t, strings.contains(server.last_error, "tool inexistente"),
        fmt.tprintf("erro: %s", server.last_error))
}

@(test)
test_mcp_integration_argumentos_invalidos :: proc(t: ^testing.T) {
    server, ok := mcp.server_start("fake", FAKE_CMD)
    if !ok {
        testing.expect(t, false, "servidor falso deveria subir")
        return
    }
    defer mcp.server_destroy(server)

    // JSON quebrado vira `{}`: a ferramenta valida, não o transporte.
    text, is_error, call_ok := mcp.server_call_tool(server, "add", `{isto não é json`)
    defer delete(text)
    testing.expect(t, call_ok)
    testing.expect(t, is_error)
}

@(test)
test_mcp_integration_comando_inexistente :: proc(t: ^testing.T) {
    server, ok := mcp.server_start("burado", []string{"/caminho/que/nao/existe"})
    testing.expect(t, !ok, "comando inexistente não deve virar servidor")
    testing.expect(t, server == nil)
}
