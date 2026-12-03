package tests

import "core:testing"
import "core:strings"
import "core:sync"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:time"
import "core:net"
import "core:thread"

import "base:runtime"

import mcp "../src/adapters/mcp"
import tools "../src/adapters/tools"

FAKE_CMD := []string{"python3", "tests/fake_stdio_mcp.py"}

// Ver `start_fake_http`: serializa a subida dos processos de teste.
FAKE_START_LOCK: sync.Mutex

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
    // Serializa a SUBIDA dos `python3` da suíte: com 8 threads de teste
    // subindo intérpretes ao mesmo tempo, o handshake de um deles estoura o
    // tempo de espera e o teste falha por disputa de recurso, não por defeito.
    // O lock cobre só a subida (até a porta/prompt responder).
    sync.mutex_lock(&FAKE_START_LOCK)
    defer sync.mutex_unlock(&FAKE_START_LOCK)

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
    PORT := free_port(t)
    defer delete(PORT)
    p := start_fake_http(PORT)
    defer {
        kill_err := os.process_kill(p)
        _ = kill_err
        state, wait_err := os.process_wait(p, 5 * time.Second)
        _ = state
        _ = wait_err
    }
    time.sleep(300 * time.Millisecond)
    testing.expect(t, p != {}, "servidor HTTP falso deveria subir")
    if p == {} do return

    server, ok := mcp.server_start_http("figma", fmt.tprintf("http://127.0.0.1:%s/mcp", PORT))
    if !ok {
        testing.expect(t, false, fmt.tprintf("handshake HTTP deveria funcionar (servidor vivo? porta %s ocupada?)", PORT))
    }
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
    PORT := free_port(t)
    defer delete(PORT)
    p := start_fake_http(PORT)
    defer {
        kill_err := os.process_kill(p)
        _ = kill_err
        state, wait_err := os.process_wait(p, 5 * time.Second)
        _ = state
        _ = wait_err
    }
    time.sleep(300 * time.Millisecond)

    server, ok := mcp.server_start_http("figma", fmt.tprintf("http://127.0.0.1:%s/mcp", PORT))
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
    PORT := free_port(t)
    defer delete(PORT)
    p := start_fake_http(PORT)
    defer {
        kill_err := os.process_kill(p)
        _ = kill_err
        state, wait_err := os.process_wait(p, 5 * time.Second)
        _ = state
        _ = wait_err
    }
    time.sleep(300 * time.Millisecond)

    server, ok := mcp.server_start_http("figma", fmt.tprintf("http://127.0.0.1:%s/mcp", PORT))
    if !ok {
        testing.expect(t, false, "servidor HTTP falso deveria conectar")
        return
    }
    defer mcp.server_destroy(server)

    _, _, called := mcp.server_call_tool(server, "inexistente", `{}`)
    testing.expect(t, !called, "erro JSON-RPC deve falhar a chamada")
    err_text := mcp.server_last_error(server)
    defer delete(err_text)
    testing.expect(t, strings.contains(err_text, "ferramenta desconhecida"), err_text)
}

@(test)
test_mcp_http_servidor_fora_do_ar :: proc(t: ^testing.T) {
    server, ok := mcp.server_start_http("morto", "http://127.0.0.1:3899/mcp")
    testing.expect(t, !ok, "conexão com porta fechada deve falhar")
    testing.expect(t, server == nil)
}

// --- OAuth 2.1 de ponta a ponta (servidor falso com metadata/DCR/PKCE) ---

// Sobe o servidor OAuth falso numa porta própria.
start_fake_oauth :: proc(port: string) -> os.Process {
    sync.mutex_lock(&FAKE_START_LOCK)
    defer sync.mutex_unlock(&FAKE_START_LOCK)

    _ = os.remove("/tmp/fake_oauth_log.json")
    desc := os.Process_Desc {
        command = []string{"python3", "tests/fake_oauth_mcp.py", port},
    }
    p, err := os.process_start(desc)
    if err != nil {
        fmt.println("não foi possível subir o servidor OAuth falso:", err)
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

stop_fake :: proc(p: os.Process) {
    kill_err := os.process_kill(p)
    _ = kill_err
    state, wait_err := os.process_wait(p, 5 * time.Second)
    _ = state
    _ = wait_err
}

// Os testes do pacote rodam em paralelo (2 threads por padrão) e este setup
// mexe em variáveis de ambiente globais do processo — além de disputar a mesma
// porta de callback. Sem serializar, um teste derruba o outro e a suite falha
// de forma intermitente (era ~30% das execuções).
OAUTH_ENV_LOCK: sync.Mutex


// Porta livre de verdade: o SO escolhe uma, o teste fecha e o mock a usa logo
// em seguida. Portas fixas faziam duas execuções da suíte (ou um resíduo de
// execução anterior) colidirem — a falha aparecia só em CI ou sob carga.
free_port :: proc(t: ^testing.T) -> string {
    ep, parsed := net.parse_endpoint("127.0.0.1:0")
    if !parsed {
        testing.expect(t, false, "não conseguiu montar endpoint para reservar porta")
        return "0"
    }

    sock, bind_err := net.listen_tcp(ep)
    if bind_err != nil {
        testing.expectf(t, false, "não conseguiu reservar porta: %v", bind_err)
        return "0"
    }

    bound, info_err := net.bound_endpoint(sock)
    net.close(sock)
    if info_err != nil {
        testing.expectf(t, false, "não conseguiu ler a porta reservada: %v", info_err)
        return "0"
    }
    text := net.endpoint_to_string(bound, context.temp_allocator)

    idx := strings.last_index(text, ":")
    if idx < 0 do return "0"
    return strings.clone(text[idx + 1:])
}

// Configura o dublê de navegador (`AGNT_OAUTH_BROWSER`) e a porta do callback
// local, para os testes não dependerem de `xdg-open` nem da porta padrão.
oauth_test_setup :: proc(callback_port: string, config_dir := "") {
    sync.mutex_lock(&OAUTH_ENV_LOCK)
    if len(config_dir) > 0 {
        // `AGNT_CONFIG_DIR` também é global do processo: só pode ficar alterado
        // enquanto o lock estiver tomado.
        _ = os.set_env("AGNT_CONFIG_DIR", config_dir)
    }
    // O ambiente de teste não tem DISPLAY: `auto` resolveria para `paste`.
    // Estes testes exercitam o fluxo de CALLBACK, então fixam o modo — que é
    // justamente o comportamento documentado (modo explícito não é sobrescrito).
    _ = os.set_env("AGNT_OAUTH_MODE", "callback")
    _ = os.set_env("AGNT_OAUTH_BROWSER", "tests/fake_browser.sh")
    _ = os.set_env("AGNT_OAUTH_CALLBACK_PORT", callback_port)
    _ = os.set_env("AGNT_OAUTH_TIMEOUT", "20")
}

oauth_test_teardown :: proc() {
    _ = os.unset_env("AGNT_OAUTH_BROWSER")
    _ = os.unset_env("AGNT_OAUTH_MODE")
    _ = os.unset_env("AGNT_OAUTH_CALLBACK_PORT")
    _ = os.unset_env("AGNT_OAUTH_TIMEOUT")
    _ = os.unset_env("AGNT_CONFIG_DIR")
    sync.mutex_unlock(&OAUTH_ENV_LOCK)
}

@(test)
test_oauth_fluxo_completo_e_refresh :: proc(t: ^testing.T) {
    // Diretório de configuração próprio: o store de tokens não pode vazar
    // para o ambiente real (~/.agnt/config/oauth.json).
    config_home := "/tmp/agnt_oauth_cfg"
    os.remove_all(config_home) // limpa execuções anteriores
    os.make_directory_all(config_home)
    defer os.remove_all(config_home)

    callback_port := free_port(t)
    defer delete(callback_port)
    oauth_test_setup(callback_port, config_home)
    defer oauth_test_teardown()

    PORT := free_port(t)
    defer delete(PORT)
    p := start_fake_oauth(PORT)
    defer if p != {} do stop_fake(p)
    testing.expect(t, p != {}, "servidor OAuth falso deveria subir")
    if p == {} do return
    time.sleep(200 * time.Millisecond)

    url := fmt.tprintf("http://127.0.0.1:%s/mcp", PORT)

    // 1) Sem token: 401 + descoberta + DCR + PKCE + troca do código.
    server, ok := mcp.server_start_http("oauth-fake", url, mcp.Http_Options{oauth = true})
    testing.expect(t, ok, "autorização interativa deveria completar")
    if !ok do return
    testing.expect(t, len(server.oauth_tokens.access_token) > 0, "access token deveria existir")
    testing.expect(t, len(server.oauth_tokens.refresh_token) > 0, "refresh token deveria existir")
    testing.expect(t, server.oauth_tokens.expires_at > 0, "expires_at deveria ser preenchido")

    testing.expect(t, mcp.server_list_tools(server))
    testing.expect_value(t, len(server.tools), 1)
    if len(server.tools) == 1 {
        testing.expect_value(t, server.tools[0].name, "quem_sou_eu")
    }
    mcp.server_destroy(server)

    // 2) O token foi salvo e é reutilizado (sem novo /authorize).
    saved, has_saved := mcp.load_tokens("oauth-fake")
    defer mcp.oauth_tokens_destroy(&saved)
    testing.expect(t, has_saved, "tokens deveriam estar em oauth.json")
    testing.expect_value(t, mcp.oauth_store_path(context.temp_allocator), fmt.tprintf("%s/oauth.json", config_home))

    again, ok2 := mcp.server_start_http("oauth-fake", url, mcp.Http_Options{oauth = true})
    testing.expect(t, ok2, "token salvo deveria ser reaproveitado")
    if ok2 do mcp.server_destroy(again)

    // 3) Tokens expirados no servidor → refresh sem abrir navegador.
    expire, sent := mcp.http_request(mcp.Http_Request {
        method = "GET",
        url    = fmt.tprintf("http://127.0.0.1:%s/oauth/control/expire", PORT),
        accept = "application/json",
    })
    testing.expect(t, sent)
    if sent {
        testing.expect_value(t, expire.status, 200)
        mcp.http_response_destroy(&expire)
    }

    refreshed, ok3 := mcp.server_start_http("oauth-fake", url, mcp.Http_Options{oauth = true})
    testing.expect(t, ok3, "refresh deveria manter a conexão")
    if ok3 do mcp.server_destroy(refreshed)

    // O servidor viu um grant `refresh_token`, sem novo `authorize`.
    log_resp, log_ok := mcp.http_request(mcp.Http_Request {
        method = "GET",
        url    = fmt.tprintf("http://127.0.0.1:%s/oauth/control/log", PORT),
        accept = "application/json",
    })
    if log_ok {
        defer mcp.http_response_destroy(&log_resp)
        testing.expect(t, strings.contains(log_resp.body, "refresh_token"), "log deveria ter grant refresh_token")
    }
}

@(test)
test_oauth_exigido_sem_flag :: proc(t: ^testing.T) {
    PORT := free_port(t)
    defer delete(PORT)
    p := start_fake_oauth(PORT)
    defer if p != {} do stop_fake(p)
    testing.expect(t, p != {}, "servidor OAuth falso deveria subir")
    if p == {} do return
    time.sleep(200 * time.Millisecond)

    // Sem `oauth: true` o cliente não deve abrir navegador: falha limpa.
    server, ok := mcp.server_start_http("sem-oauth", fmt.tprintf("http://127.0.0.1:%s/mcp", PORT))
    testing.expect(t, !ok, "servidor que exige OAuth deve falhar sem a flag")
    testing.expect(t, server == nil)
}

@(test)
test_oauth_client_preregistrado_sem_dcr :: proc(t: ^testing.T) {
    config_home := "/tmp/agnt_oauth_cfg_dcr"
    os.remove_all(config_home)
    os.make_directory_all(config_home)
    defer os.remove_all(config_home)

    callback_port := free_port(t)
    defer delete(callback_port)
    oauth_test_setup(callback_port, config_home)
    defer oauth_test_teardown()

    // Servidor no modo Figma: não anuncia `registration_endpoint`.
    PORT := free_port(t)
    defer delete(PORT)
    p, start_err := os.process_start(os.Process_Desc {
        command = []string{"python3", "tests/fake_oauth_mcp.py", PORT, "--no-dcr"},
    })
    testing.expect(t, start_err == nil, "servidor deveria subir")
    if start_err != nil do return
    defer if p != {} do stop_fake(p)
    time.sleep(300 * time.Millisecond)

    url := fmt.tprintf("http://127.0.0.1:%s/mcp", PORT)

    // Sem client pré-registrado: falha explicativa, sem navegador.
    _, no_client := mcp.server_start_http("figma", url, mcp.Http_Options {
        oauth = true,
        client_id = "",
    })
    testing.expect(t, !no_client, "sem DCR e sem client_id não há como autorizar")

    // Com o client da config: fluxo completa.
    server, ok := mcp.server_start_http("figma", url, mcp.Http_Options {
        oauth     = true,
        client_id = "figma-client",
    })
    testing.expect(t, ok, "client pré-registrado deveria autorizar")
    if ok do mcp.server_destroy(server)
}

// --- Concorrência no transporte stdio ---
//
// Regressão do bug estrutural: um único pipe e um único buffer, sem
// correlação por `id`, faziam cada thread consumir a resposta da outra até
// todas travarem em `server_read_line`.

Concurrent_Ctx :: struct {
    id:     int,
    server: ^mcp.Server,
    ok:     int,
    fail:   int,
    wrong:  int,
}

concurrent_worker :: proc(t: ^thread.Thread) {
    ctx := cast(^Concurrent_Ctx)t.data
    for i in 0..<10 {
        mine := fmt.aprintf("t%d-%d", ctx.id, i)
        // Literal JSON não pode ir em tprintf: `{` é especificador de formato.
        args := fmt.aprintf(`%s%s%s`, `{"text":"`, mine, `"}`)
        text, _, ok := mcp.server_call_tool(ctx.server, "echo", args)
        if !ok {
            ctx.fail += 1
            delete(text)
            delete(args)
            delete(mine)
            continue
        }
        expected := fmt.aprintf("%s%s", "echo: ", mine)
        if text != expected {
            ctx.wrong += 1
        } else {
            ctx.ok += 1
        }
        delete(expected)
        delete(text)
        delete(args)
        delete(mine)
    }
}

@(test)
test_mcp_stdio_concorrencia_por_id :: proc(t: ^testing.T) {
    server, ok := mcp.server_start("fake", FAKE_CMD)
    testing.expect(t, ok, "servidor stdio deveria subir")
    if !ok do return
    defer mcp.server_destroy(server)

    N :: 4
    PER_WORKER :: 10
    ctxs := make([]Concurrent_Ctx, N)
    threads := make([]^thread.Thread, N)
    for i in 0..<N {
        ctxs[i].id = i
        ctxs[i].server = server
        threads[i] = thread.create(concurrent_worker)
        threads[i].data = &ctxs[i]
        thread.start(threads[i])
    }
    for i in 0..<N {
        thread.join(threads[i])
        thread.destroy(threads[i])
    }

    ok_count, fail_count, wrong_count := 0, 0, 0
    for c in ctxs {
        ok_count += c.ok
        fail_count += c.fail
        wrong_count += c.wrong
    }
    delete(ctxs)
    delete(threads)

    testing.expect_value(t, fail_count, 0)
    testing.expect_value(t, wrong_count, 0) // resposta de outro pedido = correlação quebrada
    testing.expect_value(t, ok_count, N * PER_WORKER)
}

@(test)
test_mcp_stdio_servidor_morre_com_threads_esperando :: proc(t: ^testing.T) {
    // Servidor que sai depois de listar: a thread leitora deve acordar todos
    // os que esperam, sem travar o processo.
    server, ok := mcp.server_start("morre", []string{"python3", "tests/fake_dying_mcp.py"})
    testing.expect(t, ok, "servidor deveria subir e listar")
    if !ok do return
    defer mcp.server_destroy(server)

    start := time.now()
    text, _, called := mcp.server_call_tool(server, "qualquer", `{}`)
    elapsed := time.since(start)
    delete(text)

    testing.expect(t, !called, "chamada em servidor morto deve falhar")
    testing.expect(t, elapsed < 5 * time.Second,
        fmt.tprintf("deveria falhar rápido, levou %v", elapsed))
}

// --- Reconexão de servidor MCP morto ---

@(test)
test_mcp_reconecta_servidor_que_morreu :: proc(t: ^testing.T) {
    sentinel := "/tmp/agnt_flaky_mcp_sentinel"
    os.remove(sentinel)
    defer os.remove(sentinel)

    server, ok := mcp.server_start("flaky", []string{"python3", "tests/fake_flaky_mcp.py", sentinel})
    testing.expect(t, ok, "servidor deveria subir e listar")
    if !ok do return
    defer mcp.server_destroy(server)

    // A primeira chamada encontra o processo morto, reconecta e responde
    // dentro da mesma tool call. Antes da correção o servidor ficava
    // inutilizável até reiniciar o agente (e a tentativa travava por 120 s).
    started := time.now()
    text, is_err, first_ok := mcp.server_call_tool(server, "eco", `{"text":"depois"}`)
    defer delete(text)
    elapsed := time.since(started)

    testing.expectf(t, elapsed < 30 * time.Second,
        fmt.tprintf("reconexão levou %v (não pode esperar o timeout de 120 s)", elapsed))
    testing.expect(t, first_ok, "a chamada deveria funcionar após reconectar")
    testing.expect(t, !is_err)
    testing.expect_value(t, text, "eco: depois")

    // O servidor volta a estar saudável.
    testing.expect(t, !server.dead, "depois de reconectar não pode seguir marcado como morto")
    testing.expect(t, server.alive)

    // E as chamadas seguintes também funcionam.
    again, _, again_ok := mcp.server_call_tool(server, "eco", `{"text":"mais"}`)
    defer delete(again)
    testing.expect(t, again_ok)
    testing.expect_value(t, again, "eco: mais")
}

@(test)
test_mcp_servidor_morto_nao_derruba_outras_tools :: proc(t: ^testing.T) {
    // Dois servidores: um vivo, um morto. As tools do vivo continuam.
    alive, ok_a := mcp.server_start("vivo", []string{"python3", "tests/fake_stdio_mcp.py"})
    testing.expect(t, ok_a)
    if !ok_a do return
    defer mcp.server_destroy(alive)

    dead, ok_d := mcp.server_start("morre", []string{"python3", "tests/fake_dying_mcp.py"})
    if !ok_d {
        fmt.printf("DIAG: subir servidor 'morre' falhou; last_error=%q alive=%v dead=%v\n",
            mcp.server_last_error(dead), dead != nil ? dead.alive : false, dead != nil ? dead.dead : false)
    }
    testing.expect(t, ok_d)
    if !ok_d do return
    defer mcp.server_destroy(dead)

    _, _, dead_ok := mcp.server_call_tool(dead, "qualquer", `{}`)
    testing.expect(t, !dead_ok, "servidor morto deveria falhar")

    // O outro servidor não pode ser afetado.
    text, is_err, alive_ok := mcp.server_call_tool(alive, "echo", `{"text":"vivo"}`)
    defer delete(text)
    testing.expect(t, alive_ok, "servidor vivo deveria continuar respondendo")
    testing.expect(t, !is_err)
    testing.expect_value(t, text, "echo: vivo")
}


// --- ownership e concorrência (RFC 006 §3.6) ---

// A unidade de entrega do stdio é o `Pending`: a leitora publica `line` e
// marca `ready` sob `pending_lock`, e só então faz `sema_post`. O waiter
// adquire o mesmo lock antes de ler e de liberar. A barreira abaixo repete a
// ordem 200 vezes: se o waiter liberar antes da leitora terminar, a leitura
// seguinte é uso após free (e o ASan acusa).
Pending_Reader :: struct {
    server: ^mcp.Server,
    pending: ^mcp.Pending,
    line:    string,
}

pending_reader_writes :: proc(t: ^thread.Thread) {
    ctx := cast(^Pending_Reader)t.data
    sync.mutex_lock(&ctx.server.pending_lock)
    ctx.pending.line = ctx.line
    ctx.pending.ready = true
    sync.sema_post(&ctx.pending.done)
    sync.mutex_unlock(&ctx.server.pending_lock)
}

@(test)
test_mcp_pending_timeout :: proc(t: ^testing.T) {
    // Timeout de verdade (sem resposta) não pode liberar o `Pending` enquanto
    // a leitora ainda pode escrever nele.
    server: mcp.Server
    no_reply := new(mcp.Pending)
    defer free(no_reply)

    delivered := sync.sema_wait_with_timeout(&no_reply.done, 5 * time.Millisecond)
    testing.expect(t, !delivered, "sem leitora, a espera tem que expirar")

    sync.mutex_lock(&server.pending_lock)
    ready := no_reply.ready
    sync.mutex_unlock(&server.pending_lock)
    testing.expect(t, !ready, "timeout não pode marcar a entrega")

    // A corrida leitora/waiter, repetida com a mesma ordem do código real.
    const_text := strings.clone("linha de resposta")
    defer delete(const_text)

    for _ in 0..<200 {
        shared: mcp.Server
        pending := new(mcp.Pending)
        ctx := Pending_Reader{&shared, pending, const_text}

        reader := thread.create(pending_reader_writes)
        reader.data = &ctx
        thread.start(reader)

        delivered_ok := sync.sema_wait_with_timeout(&pending.done, 2 * time.Second)
        testing.expect(t, delivered_ok, "a leitora deveria sinalizar a entrega")
        if !delivered_ok {
            thread.join(reader)
            thread.destroy(reader)
            free(pending)
            continue
        }

        // Só depois de adquirir o lock o waiter pode ler e liberar.
        sync.mutex_lock(&shared.pending_lock)
        saw_ready := pending.ready
        line := pending.line
        sync.mutex_unlock(&shared.pending_lock)

        testing.expect(t, saw_ready, "sema_post depois de ready, sob o lock")
        testing.expect_value(t, line, "linha de resposta")

        free(pending)
        thread.join(reader)
        thread.destroy(reader)
    }
}

@(test)
test_mcp_stdio_linha_liberada :: proc(t: ^testing.T) {
    server, ok := mcp.server_start("fake", FAKE_CMD)
    testing.expect(t, ok, "servidor falso deveria subir")
    if !ok do return

    track: mem.Tracking_Allocator
    mem.tracking_allocator_init(&track, context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    alloc := mem.tracking_allocator(&track)

    // A linha é alocada na thread leitora e liberada no waiter: o alocador
    // precisa ser o mesmo e thread-safe.
    previous_allocator := server.allocator
    server.allocator = alloc

    for i in 0..<20 {
        text, is_error, called := mcp.server_call_tool(server, "echo", `{"text":"x"}`)
        testing.expect(t, called, "tools/call deveria responder")
        testing.expect(t, !is_error)
        testing.expect_value(t, text, "echo: x")
        delete(text)
    }

    testing.expect_value(t, track.current_memory_allocated, i64(0))
    testing.expect_value(t, len(track.allocation_map), 0)

    server.allocator = previous_allocator
    mcp.server_destroy(server)
}

@(test)
test_mcp_reconexao_catalogo :: proc(t: ^testing.T) {
    track: mem.Tracking_Allocator
    mem.tracking_allocator_init(&track, context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    alloc := mem.tracking_allocator(&track)

    orig := context.allocator
    context.allocator = alloc
    defer context.allocator = orig

    s := new(mcp.Server)
    s.allocator = alloc
    s.name = strings.clone("srv", alloc)
    s.tools = make([dynamic]mcp.Remote_Tool, alloc)
    append(&s.tools, mcp.Remote_Tool {
        name = strings.clone("eco", alloc),
        description = strings.clone("descrição remota", alloc),
        schema_json = strings.clone(`{"type":"object"}`, alloc),
    })

    remote := s.tools[0]
    mcp_tools := tools.make_mcp_tools([]^mcp.Server{s}, nil)
    testing.expect_value(t, len(mcp_tools), 1)

    if len(mcp_tools) == 1 {
        data := cast(^tools.MCP_Tool_Data)mcp_tools[0].data
        testing.expect(t, data != nil)
        if data != nil do testing.expect(t, data.server == s)

        testing.expect_value(t, mcp_tools[0].name, "mcp__srv__eco")
        // Clones, não empréstimos do catálogo do servidor.
        testing.expect(t, raw_data(mcp_tools[0].description) != raw_data(remote.description))
        testing.expect(t, raw_data(mcp_tools[0].parameters_json) != raw_data(remote.schema_json))
        if data != nil do testing.expect(t, raw_data(data.remote_name) != raw_data(remote.name))

        // `mcp_refresh_tools` libera o catálogo antigo; a tool em uso continua
        // válida porque guarda cópias.
        for item in s.tools {
            delete(item.name, alloc)
            delete(item.description, alloc)
            delete(item.schema_json, alloc)
        }
        clear(&s.tools)

        testing.expect_value(t, mcp_tools[0].description, "descrição remota")
        testing.expect_value(t, mcp_tools[0].parameters_json, `{"type":"object"}`)
        if data != nil do testing.expect_value(t, data.remote_name, "eco")
    }

    tools.destroy_mcp_tools(&mcp_tools)
    testing.expect_value(t, len(mcp_tools), 0)
    mcp.server_destroy(s)

    testing.expect_value(t, track.current_memory_allocated, i64(0))
    testing.expect_value(t, len(track.allocation_map), 0)
}

// --- OAuth: dois refreshes concorrentes ---

Bearer_Ctx :: struct {
    server: ^mcp.Server,
    token:  string,
    ok:     bool,
}

bearer_worker :: proc(t: ^thread.Thread) {
    ctx := cast(^Bearer_Ctx)t.data
    ctx.token, ctx.ok = mcp.server_bearer(ctx.server)
}

TOKEN_SERVER_SRC :: `import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
COUNT_PATH = sys.argv[2]
class H(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        self.rfile.read(n)
        with open(COUNT_PATH) as f:
            count = int(f.read() or "0")
        with open(COUNT_PATH, "w") as f:
            f.write(str(count + 1))
        body = json.dumps({"access_token": "novo-token", "refresh_token": "r2", "token_type": "Bearer", "expires_in": 3600}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
`

start_fake_token_server :: proc(port, count_path: string) -> os.Process {
    desc := os.Process_Desc {
        command = []string{"python3", "-c", TOKEN_SERVER_SRC, port, count_path},
    }
    p, err := os.process_start(desc)
    if err != nil do return {}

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

refresh_count :: proc(path: string) -> int {
    data, read_err := os.read_entire_file(path, context.allocator)
    if read_err != nil do return -1
    defer delete(data)
    count, parsed := strconv.parse_int(strings.trim_space(string(data)))
    if !parsed do return -1
    return count
}

@(test)
test_oauth_dois_refreshes :: proc(t: ^testing.T) {
    // Duas tools MCP paralelas com o token expirando: a renovação serializa e
    // cada chamador recebe uma cópia própria. Sem o lock, um refresh destrói
    // o token que o outro acabou de emprestar (double free).
    sync.mutex_lock(&OAUTH_ENV_LOCK)
    defer sync.mutex_unlock(&OAUTH_ENV_LOCK)

    config_home := "/tmp/agnt_oauth_refresh_cfg"
    os.remove_all(config_home)
    os.make_directory_all(config_home)
    defer os.remove_all(config_home)
    _ = os.set_env("AGNT_CONFIG_DIR", config_home)
    defer _ = os.unset_env("AGNT_CONFIG_DIR")

    PORT := free_port(t)
    defer delete(PORT)
    count_path := fmt.tprintf("/tmp/agnt_oauth_refresh_count_%s", PORT)
    defer os.remove(count_path)
    // O contador precisa existir antes do primeiro POST (o mock lê o arquivo).
    _ = os.write_entire_file(count_path, "0")

    p := start_fake_token_server(PORT, count_path)
    testing.expect(t, p != {}, "servidor de token falso deveria subir")
    if p == {} do return
    defer {
        kill_err := os.process_kill(p)
        _ = kill_err
        _, _ = os.process_wait(p, 5 * time.Second)
    }
    time.sleep(200 * time.Millisecond)

    heap := runtime.heap_allocator()
    s := new(mcp.Server, heap)
    s.allocator = heap
    s.name = strings.clone("oauth-concorrente", heap)
    s.oauth = true
    s.oauth_tokens = mcp.OAuth_Tokens {
        access_token  = strings.clone("token-velho", heap),
        refresh_token = strings.clone("refresh-1", heap),
        token_type    = strings.clone("Bearer", heap),
        token_endpoint = strings.clone(fmt.tprintf("http://127.0.0.1:%s/token", PORT), heap),
        expires_at    = time.to_unix_seconds(time.now()) - 600,
    }

    N :: 8
    ctxs := make([]Bearer_Ctx, N, heap)
    defer delete(ctxs, heap)
    threads := make([]^thread.Thread, N, heap)
    defer delete(threads, heap)

    for i in 0..<N {
        ctxs[i].server = s
        threads[i] = thread.create(bearer_worker)
        threads[i].data = &ctxs[i]
        thread.start(threads[i])
    }
    for i in 0..<N {
        thread.join(threads[i])
        thread.destroy(threads[i])
    }

    for i in 0..<N {
        testing.expect(t, ctxs[i].ok, "bearer deveria existir depois do refresh")
        testing.expect_value(t, ctxs[i].token, "novo-token")
        if i > 0 && len(ctxs[i].token) > 0 && len(ctxs[i - 1].token) > 0 {
            testing.expect(t, raw_data(ctxs[i].token) != raw_data(ctxs[i - 1].token),
                "cada chamador recebe um clone do bearer")
        }
    }

    testing.expect_value(t, refresh_count(count_path), 1)

    // A cópia do chamador continua válida depois de o dono ser destruído.
    first_copy := strings.clone(ctxs[0].token, heap)
    defer delete(first_copy, heap)
    mcp.server_destroy(s)
    testing.expect_value(t, first_copy, "novo-token")

    for i in 0..<N do delete(ctxs[i].token, heap)
}

@(test)
test_mcp_server_usa_heap_para_estado_cross_thread :: proc(t: ^testing.T) {
    // O leitor do stdio e os waiters tocam o estado do Server em threads
    // diferentes. O `context.allocator` do teste é um tracking allocator (não
    // thread-safe); o Server precisa registrar o heap.
    server, ok := mcp.server_start("fake", FAKE_CMD)
    testing.expect(t, ok, "servidor falso deveria subir")
    if !ok do return
    defer mcp.server_destroy(server)

    testing.expect(t, server.allocator.procedure == runtime.heap_allocator().procedure,
        "Server deve usar heap para buffers que cruzam threads")
}
