package tests

// O bloco 1 desta rodada fechou a superfície pública de dois arquivos grandes:
// `agnt_util/http_client.odin` e `adapters/mcp/client.odin` declaram ~25 procs
// top-level cada, mas só 4 são API de verdade. Todo o resto virou
// `@(private="file")` (ou `@(private)` quando outro arquivo do pacote usa).
//
// Odin não tem reflexão: não dá para perguntar em tempo de execução "este símbolo
// está privado?". O que dá para travar é a INTENÇÃO, por compilação — o bloco
// abaixo (comentado, proposital) é a sonda que falha se alguém reabrir a
// superfície:
//
//     import agnt_util "../src/agnt_util"
//     import mcp "../src/adapters/mcp"
//
//     _ :: proc() {
//         agnt_util.conn_open       // erro de compilação se voltar a ser público
//         agnt_util.read_chunked
//         mcp.server_request
//         mcp.reader_loop
//     }
//
// Como o projeto não tem teste-de-compilação, o registro fica aqui e a garantia
// operante é: `odin check src` quebra no momento em que um interno é usado de
// fora — que é exatamente o sintoma que se queria impedir.

import "core:testing"

import agnt_util "../src/agnt_util"
import mcp "../src/adapters/mcp"

@(test)
test_public_api_of_http_client_is_small_and_works :: proc(t: ^testing.T) {
    // O que continua público tem que continuar utilizável: se um dia um destes
    // virar privado por engano, o projeto não compila — mas este teste documenta
    // qual é a API, para o erro ser óbvio.
    req := agnt_util.Http_Request {
        method = "GET",
        url    = "http://127.0.0.1:9/x",
    }
    _ = req

    resp: agnt_util.Http_Response
    agnt_util.http_response_destroy(&resp)

    u, ok := agnt_util.url_parse("http://exemplo:8080/a")
    testing.expect(t, ok)
    testing.expect_value(t, u.port, 8080)
}

@(test)
test_public_api_of_mcp_client_is_small_and_works :: proc(t: ^testing.T) {
    // `Server` é público (é o handle que o resto do projeto carrega); o
    // construtor é `server_start`/`server_start_http`. Aqui só se verifica que o
    // handle existe e que os campos usados de fora seguem acessíveis.
    s := new(mcp.Server)
    defer free(s)

    s.name = "x"
    testing.expect_value(t, s.name, "x")

    // `server_destroy(nil)` e `server_stop` não podem explodir com handle vazio:
    // é o caminho de falha de conexão, que roda em toda máquina sem MCP.
    mcp.server_destroy(nil)

    // `server_last_error` continua público: `main.odin` e `tools/mcp_tool.odin`
    // dependem dele para a mensagem de erro.
    empty := mcp.Server{}
    _ = mcp.server_last_error(&empty)
}
