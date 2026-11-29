package tests

import "core:testing"
import "core:strings"
import "core:fmt"
import "core:os"
import "core:time"
import "core:net"

import mcp "../src/adapters/mcp"

FAKE_CMD := []string{"python3", "tests/fake_stdio_mcp.py"}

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

// --- Transporte Streamable HTTP ---

// Portas distintas por test: a suíte roda em várias threads e dois servidores
// na mesma porta fariam o segundo falhar com EADDRINUSE.
// Sobe o servidor falso em background e espera a porta aceitar conexão.
start_fake_http :: proc(port: string) -> os.Process {
    desc := os.Process_Desc {
        command = []string{"python3", "tests/fake_http_mcp.py", port},
    }
    p, err := os.process_start(desc)
    if err != nil {
        fmt.println("não foi possível subir o servidor HTTP falso:", err)
        return {}
    }

    for _ in 0..<50 {
        sock, sock_err := net.dial_tcp_from_hostname_and_port_string(fmt.tprintf("127.0.0.1:%s", port))
        if sock_err == nil {
            net.close(sock)
            return p
        }
        time.sleep(100 * time.Millisecond)
    }
    return p
}

@(test)
test_mcp_http_handshake_e_lista :: proc(t: ^testing.T) {
    PORT :: "3871"
    p := start_fake_http(PORT)
    defer {
        kill_err := os.process_kill(p)
        _ = kill_err
        state, wait_err := os.process_wait(p, 5 * time.Second)
        _ = state
        _ = wait_err
    }
    time.sleep(300 * time.Millisecond)

    server, ok := mcp.server_start_http("figma", "http://127.0.0.1:3871/mcp")
    testing.expect(t, ok, fmt.tprintf("handshake HTTP deveria funcionar (%s)", mcp.server_last_error(nil)))
    if !ok do return
    defer mcp.server_destroy(server)

    testing.expect(t, len(server.session_id) > 0, "initialize deveria devolver Mcp-Session-Id")

    // tools/list vem em text/event-stream.
    testing.expect(t, mcp.server_list_tools(server))
    testing.expect_value(t, len(server.tools), 2)
    if len(server.tools) == 2 {
        testing.expect_value(t, server.tools[0].name, "echo")
        testing.expect_value(t, server.tools[1].name, "soma")
        testing.expect(t, strings.contains(server.tools[0].schema_json, `"text"`))
    }
}

@(test)
test_mcp_http_call :: proc(t: ^testing.T) {
    PORT :: "3872"
    p := start_fake_http(PORT)
    defer {
        kill_err := os.process_kill(p)
        _ = kill_err
        state, wait_err := os.process_wait(p, 5 * time.Second)
        _ = state
        _ = wait_err
    }
    time.sleep(300 * time.Millisecond)

    server, ok := mcp.server_start_http("figma", "http://127.0.0.1:3872/mcp")
    if !ok {
        testing.expect(t, false, "servidor HTTP falso deveria conectar")
        return
    }
    defer mcp.server_destroy(server)

    text, is_error, called := mcp.server_call_tool(server, "echo", `{"text":"oi"}`)
    defer delete(text)
    testing.expect(t, called)
    testing.expect(t, !is_error)
    testing.expect_value(t, text, "echo: oi")

    total, total_error, total_ok := mcp.server_call_tool(server, "soma", `{"a":40,"b":2}`)
    defer delete(total)
    testing.expect(t, total_ok)
    testing.expect(t, !total_error)
    testing.expect_value(t, total, "42")
}

@(test)
test_mcp_http_erro_do_servidor :: proc(t: ^testing.T) {
    PORT :: "3873"
    p := start_fake_http(PORT)
    defer {
        kill_err := os.process_kill(p)
        _ = kill_err
        state, wait_err := os.process_wait(p, 5 * time.Second)
        _ = state
        _ = wait_err
    }
    time.sleep(300 * time.Millisecond)

    server, ok := mcp.server_start_http("figma", "http://127.0.0.1:3873/mcp")
    if !ok {
        testing.expect(t, false, "servidor HTTP falso deveria conectar")
        return
    }
    defer mcp.server_destroy(server)

    _, _, called := mcp.server_call_tool(server, "inexistente", `{}`)
    testing.expect(t, !called, "erro JSON-RPC deve falhar a chamada")
    err_text := mcp.server_last_error(server)
    testing.expect(t, strings.contains(err_text, "ferramenta desconhecida"), err_text)
}

@(test)
test_mcp_http_servidor_fora_do_ar :: proc(t: ^testing.T) {
    server, ok := mcp.server_start_http("morto", "http://127.0.0.1:3899/mcp")
    testing.expect(t, !ok, "conexão com porta fechada deve falhar")
    testing.expect(t, server == nil)
}
