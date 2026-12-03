package tests

import "core:testing"
import "core:strings"
import "core:fmt"
import "core:encoding/json"
import "core:mem"
import "core:sync"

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
    defer mcp.rpc_message_destroy(&msg)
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
    defer mcp.rpc_message_destroy(&msg)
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

// --- OAuth 2.1: peças isoladas ---

@(test)
test_oauth_parse_resource_metadata :: proc(t: ^testing.T) {
    // Formato do header emitido por servidores MCP.
    got := mcp.parse_resource_metadata_url(`Bearer error="invalid_token", resource_metadata="https://x/mcp/.well-known/oauth-protected-resource"`)
    defer delete(got)
    testing.expect_value(t, got, "https://x/mcp/.well-known/oauth-protected-resource")

    // Sem aspas, separado por vírgula.
    plain := mcp.parse_resource_metadata_url("Bearer resource_metadata=https://y/meta, realm=x")
    defer delete(plain)
    testing.expect_value(t, plain, "https://y/meta")

    empty := mcp.parse_resource_metadata_url(`Bearer error="invalid_token"`)
    defer delete(empty)
    testing.expect_value(t, empty, "")
}

@(test)
test_oauth_percent_encoding :: proc(t: ^testing.T) {
    enc := mcp.percent_encode("http://127.0.0.1:8080/callback?x=1&y=2")
    defer delete(enc)
    testing.expect_value(t, enc, "http%3A%2F%2F127.0.0.1%3A8080%2Fcallback%3Fx%3D1%26y%3D2")

    dec := mcp.percent_decode("a%20b%2Fc%3Dd+e")
    defer delete(dec)
    testing.expect_value(t, dec, "a b/c=d e")

    // Roundtrip com caracteres unicode.
    original := "escopo:mcp connect/café"
    round := mcp.percent_encode(original)
    defer delete(round)
    back := mcp.percent_decode(round)
    defer delete(back)
    testing.expect_value(t, back, original)
}

@(test)
test_oauth_pkce_s256 :: proc(t: ^testing.T) {
    // Vetor do RFC 7636, apêndice B.
    verifier := "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    challenge := mcp.pkce_challenge(verifier)
    defer delete(challenge)
    testing.expect_value(t, challenge, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
}

@(test)
test_oauth_query_param :: proc(t: ^testing.T) {
    query := "code=abc%2F123&state=xyz&error="
    code := mcp.query_param(query, "code")
    defer delete(code)
    testing.expect_value(t, code, "abc/123")

    state := mcp.query_param(query, "state")
    defer delete(state)
    testing.expect_value(t, state, "xyz")

    missing := mcp.query_param(query, "naoexiste")
    defer delete(missing)
    testing.expect_value(t, missing, "")

    // `error` sem valor precisa ser detectado como vazio, não como ausente.
    err_value := mcp.query_param("error=access_denied", "error")
    defer delete(err_value)
    testing.expect_value(t, err_value, "access_denied")
}

@(test)
test_oauth_form_urlencode :: proc(t: ^testing.T) {
    form := mcp.form_urlencode([]([2]string) {
        {"grant_type", "authorization_code"},
        {"code", "a b"},
    })
    defer delete(form)
    testing.expect_value(t, form, "grant_type=authorization_code&code=a%20b")
}

@(test)
test_oauth_montagem_urls :: proc(t: ^testing.T) {
    joined := mcp.join_url("https://auth.exemplo/", "/authorize")
    defer delete(joined)
    testing.expect_value(t, joined, "https://auth.exemplo/authorize")

    joined2 := mcp.join_url("https://auth.exemplo", "token")
    defer delete(joined2)
    testing.expect_value(t, joined2, "https://auth.exemplo/token")

    host := mcp.url_host("https://mcp.figma.com/mcp")
    testing.expect_value(t, host, "mcp.figma.com")

    host2 := mcp.url_host("http://127.0.0.1:3845/mcp")
    testing.expect_value(t, host2, "127.0.0.1:3845")
}

// --- OAuth headless (RFC 004) ---

@(test)
test_oauth_mode_padrao_e_auto :: proc(t: ^testing.T) {
    _ = os.unset_env("AGNT_OAUTH_MODE")
    testing.expect_value(t, mcp.oauth_mode_from_env(), mcp.OAuth_Mode.Auto)
}

@(test)
test_oauth_mode_le_valores :: proc(t: ^testing.T) {
    sync.mutex_lock(&OAUTH_ENV_LOCK)
    defer sync.mutex_unlock(&OAUTH_ENV_LOCK)
    os.set_env("AGNT_OAUTH_MODE", "paste")
    testing.expect_value(t, mcp.oauth_mode_from_env(), mcp.OAuth_Mode.Paste)

    os.set_env("AGNT_OAUTH_MODE", "device")
    testing.expect_value(t, mcp.oauth_mode_from_env(), mcp.OAuth_Mode.Device)

    os.set_env("AGNT_OAUTH_MODE", "callback")
    testing.expect_value(t, mcp.oauth_mode_from_env(), mcp.OAuth_Mode.Callback)

    os.set_env("AGNT_OAUTH_MODE", "coisa-estranha")
    testing.expect_value(t, mcp.oauth_mode_from_env(), mcp.OAuth_Mode.Auto)

    _ = os.unset_env("AGNT_OAUTH_MODE")
}

@(test)
test_oauth_mode_auto_vira_paste_sem_display :: proc(t: ^testing.T) {
    sync.mutex_lock(&OAUTH_ENV_LOCK)
    defer sync.mutex_unlock(&OAUTH_ENV_LOCK)
    // Sem DISPLAY e sem WAYLAND_DISPLAY não há navegador nesta máquina: é o
    // caso da VPS, e o motivo do item 8 do DEPLOY.md.
    _ = os.unset_env("DISPLAY")
    _ = os.unset_env("WAYLAND_DISPLAY")
    testing.expect_value(t, mcp.oauth_mode_resolve(.Auto), mcp.OAuth_Mode.Paste)
}

@(test)
test_oauth_mode_explicito_nao_e_sobrescrito :: proc(t: ^testing.T) {
    sync.mutex_lock(&OAUTH_ENV_LOCK)
    defer sync.mutex_unlock(&OAUTH_ENV_LOCK)
    _ = os.unset_env("DISPLAY")
    // Quem configurou `callback` sabe o que está fazendo (ex.: túnel SSH).
    testing.expect_value(t, mcp.oauth_mode_resolve(.Callback), mcp.OAuth_Mode.Callback)
    testing.expect_value(t, mcp.oauth_mode_resolve(.Device), mcp.OAuth_Mode.Device)
}

@(test)
test_oauth_timeout_aceita_sufixo :: proc(t: ^testing.T) {
    // Antes: `strconv_port` ("parser de porta") lia "10m" como 10 SEGUNDOS.
    testing.expect_value(t, mcp.parse_seconds("300", 60), 300)
    testing.expect_value(t, mcp.parse_seconds("300s", 60), 300)
    testing.expect_value(t, mcp.parse_seconds("10m", 60), 600)
    testing.expect_value(t, mcp.parse_seconds("1h", 60), 3600)
    testing.expect_value(t, mcp.parse_seconds(" 45 ", 60), 45)
}

@(test)
test_oauth_timeout_invalido_cai_no_padrao :: proc(t: ^testing.T) {
    // Errar para o lado do padrão é melhor que virar zero (espera nenhuma).
    testing.expect_value(t, mcp.parse_seconds("abc", 60), 60)
    testing.expect_value(t, mcp.parse_seconds("10x", 60), 60)
    testing.expect_value(t, mcp.parse_seconds("m", 60), 60)
    testing.expect_value(t, mcp.parse_seconds("0", 60), 60)
    testing.expect_value(t, mcp.parse_seconds("", 60), 60)
}

// --- paste-URL ---

@(test)
test_paste_url_completa :: proc(t: ^testing.T) {
    code, state, ok := mcp.parse_pasted_redirect("http://127.0.0.1:33418/callback?code=abc123&state=xyz")
    defer { delete(code); delete(state) }
    testing.expect(t, ok)
    testing.expect_value(t, code, "abc123")
    testing.expect_value(t, state, "xyz")
}

@(test)
test_paste_query_isolada :: proc(t: ^testing.T) {
    // Colagem que perdeu o começo da URL: só a query sobrevive.
    code, state, ok := mcp.parse_pasted_redirect("code=abc123&state=xyz")
    defer { delete(code); delete(state) }
    testing.expect(t, ok)
    testing.expect_value(t, code, "abc123")
    testing.expect_value(t, state, "xyz")
}

@(test)
test_paste_code_puro :: proc(t: ^testing.T) {
    // Colagem que perdeu tudo menos o código.
    code, state, ok := mcp.parse_pasted_redirect("  4/0AX4XfWh-abc_123  ")
    defer if ok { delete(code); delete(state) }
    testing.expect(t, ok)
    testing.expect_value(t, code, "4/0AX4XfWh-abc_123")
    testing.expect_value(t, state, "")
}

@(test)
test_paste_remove_aspas :: proc(t: ^testing.T) {
    // Terminal cola com aspas quando o usuário copia do navegador.
    code, state, ok := mcp.parse_pasted_redirect(`"http://127.0.0.1:1/callback?code=abc&state=s1"`)
    defer if ok { delete(code); delete(state) }
    testing.expect(t, ok)
    testing.expect_value(t, code, "abc")
    testing.expect_value(t, state, "s1")
}

@(test)
test_paste_recusa_lixo :: proc(t: ^testing.T) {
    code, state, ok := mcp.parse_pasted_redirect("isso não é um código!")
    testing.expect(t, !ok, "texto com espaço/pontuação não pode virar code")
    _ = code; _ = state

    code2, state2, ok2 := mcp.parse_pasted_redirect("")
    testing.expect(t, !ok2)
    _ = code2; _ = state2
}

@(test)
test_paste_url_de_erro :: proc(t: ^testing.T) {
    // `error=access_denied` não tem code: tem que falhar, não devolver "" como
    // se fosse sucesso.
    code, state, ok := mcp.parse_pasted_redirect("http://127.0.0.1:1/callback?error=access_denied&state=s")
    testing.expect(t, !ok)
    _ = code; _ = state
}

@(test)
test_paste_ignora_fragmento :: proc(t: ^testing.T) {
    code, state, ok := mcp.parse_pasted_redirect("http://127.0.0.1:1/callback?code=abc&state=s#frag")
    defer if ok { delete(code); delete(state) }
    testing.expect(t, ok)
    testing.expect_value(t, code, "abc")
    testing.expect_value(t, state, "s")
}

// --- device flow (RFC 8628) ---

// Devolve o objeto E o valor raiz: `value_destroy` precisa da raiz, e liberar
// só o objeto vaza (ou pior, libera parcial).
device_json :: proc(text: string) -> (obj: json.Object, root: json.Value, ok: bool) {
    value, err := json.parse(transmute([]byte)text, json.DEFAULT_SPECIFICATION, true)
    if err != nil do return nil, nil, false
    object, is_obj := value.(json.Object)
    if !is_obj {
        mcp.value_destroy(value)
        return nil, nil, false
    }
    return object, value, true
}

@(test)
test_device_le_resposta :: proc(t: ^testing.T) {
    obj, root, ok := device_json(`{"device_code":"dev-1","user_code":"ABCD-1234","verification_uri":"https://x/verify","expires_in":600,"interval":7}`)
    if !ok do testing.fail_now(t, "json inválido")
    defer mcp.value_destroy(root)
    auth, auth_ok := mcp.read_device_authorization(obj)
    defer mcp.device_authorization_destroy(&auth)
    testing.expect(t, auth_ok)
    testing.expect_value(t, auth.device_code, "dev-1")
    testing.expect_value(t, auth.user_code, "ABCD-1234")
    testing.expect_value(t, auth.verification_uri, "https://x/verify")
    testing.expect_value(t, auth.interval, 7)
    testing.expect_value(t, auth.expires_in, 600)
}

@(test)
test_device_padroes_quando_campos_faltam :: proc(t: ^testing.T) {
    // RFC: sem `interval`, 5 s. Sem `expires_in`, um padrão conservador.
    obj, root, ok := device_json(`{"device_code":"d","user_code":"U","verification_uri":"https://x"}`)
    if !ok do testing.fail_now(t, "json inválido")
    defer mcp.value_destroy(root)
    auth, auth_ok := mcp.read_device_authorization(obj)
    defer mcp.device_authorization_destroy(&auth)
    testing.expect(t, auth_ok)
    testing.expect_value(t, auth.interval, 5)
    testing.expect(t, auth.expires_in > 0)
}

@(test)
test_device_sem_campos_obrigatorios_falha :: proc(t: ^testing.T) {
    obj, root, ok := device_json(`{"user_code":"U"}`)
    if !ok do testing.fail_now(t, "json inválido")
    defer mcp.value_destroy(root)
    _, auth_ok := mcp.read_device_authorization(obj)
    testing.expect(t, !auth_ok, "sem device_code não há fluxo")
}

@(test)
test_device_slow_down_dobra_o_intervalo :: proc(t: ^testing.T) {
    // Ignorar `slow_down` faz o servidor responder `access_denied` e o fluxo
    // morrer — é a pegadinha clássica da RFC 8628.
    auth := mcp.Device_Authorization{ interval = 5 }
    first := mcp.device_poll_interval(auth, 0, false)
    testing.expect_value(t, first, 5)
    second := mcp.device_poll_interval(auth, first, true)
    testing.expect_value(t, second, 10)
    third := mcp.device_poll_interval(auth, second, true)
    testing.expect_value(t, third, 20)
    // Sem slow_down, o intervalo fica estável.
    testing.expect_value(t, mcp.device_poll_interval(auth, third, false), 20)
}

@(test)
test_device_instrucoes_mostram_codigo_e_url :: proc(t: ^testing.T) {
    // É a única coisa que o usuário tem para agir: se o código não aparecer,
    // o fluxo é inútil.
    auth := mcp.Device_Authorization {
        user_code = "ABCD-1234",
        verification_uri = "https://exemplo.com/device",
        expires_in = 600,
    }
    msg := mcp.device_instructions(auth)
    defer delete(msg)
    testing.expect(t, strings.contains(msg, "ABCD-1234"))
    testing.expect(t, strings.contains(msg, "https://exemplo.com/device"))

    with_complete := mcp.Device_Authorization {
        user_code = "ABCD-1234",
        verification_uri = "https://exemplo.com/device",
        verification_uri_complete = "https://exemplo.com/device?code=ABCD-1234",
        expires_in = 600,
    }
    msg2 := mcp.device_instructions(with_complete)
    defer delete(msg2)
    testing.expect(t, strings.contains(msg2, "verification_uri_complete") == false)
    testing.expect(t, strings.contains(msg2, "code=ABCD-1234"),
        "com URI completa, o usuário não precisa digitar o código")
}

// --- paste com leitor injetado (o fluxo real, sem terminal) ---

// Leitores isolados por teste (sem global mutável compartilhada entre threads).
reader_url_valida :: proc(prompt: string, timeout_s: int) -> (string, bool) {
    _ = prompt; _ = timeout_s
    return strings.clone("http://127.0.0.1:33418/callback?code=abc123&state=state-certo"), true
}

reader_state_errado :: proc(prompt: string, timeout_s: int) -> (string, bool) {
    _ = prompt; _ = timeout_s
    return strings.clone("http://127.0.0.1:33418/callback?code=abc123&state=de-outra-sessao"), true
}

reader_code_puro :: proc(prompt: string, timeout_s: int) -> (string, bool) {
    _ = prompt; _ = timeout_s
    return strings.clone("4/0AX4XfWh-abc_123"), true
}

reader_vazio :: proc(prompt: string, timeout_s: int) -> (string, bool) {
    _ = prompt; _ = timeout_s
    return strings.clone(""), true
}

@(test)
test_paste_autoriza_com_url_colada :: proc(t: ^testing.T) {
    // Fluxo real de `authorize_by_paste`, com o leitor injetado: evita abrir
    // navegador, listener e stdin — e ainda exercita a validação de state.
    code, ok := mcp.authorize_by_paste("https://exemplo/auth?x=1", "state-certo", reader_url_valida)
    defer if len(code) > 0 do delete(code)
    testing.expect(t, ok, "URL colada com state correto tem que autorizar")
    testing.expect_value(t, code, "abc123")
}

@(test)
test_paste_recusa_state_de_outra_sessao :: proc(t: ^testing.T) {
    // Colar URL de outra sessão (outro usuário, outra execução) tem que falhar
    // ANTES de gastar o code no servidor.
    code, ok := mcp.authorize_by_paste("https://exemplo/auth", "meu-state", reader_state_errado)
    defer if len(code) > 0 do delete(code)
    testing.expect(t, !ok, "state divergente não pode autorizar")
}

@(test)
test_paste_aceita_code_puro_sem_state :: proc(t: ^testing.T) {
    // Terminal quebrou a linha e a colagem perdeu a query: aceitar o code puro.
    code, ok := mcp.authorize_by_paste("https://exemplo/auth", "meu-state", reader_code_puro)
    defer if len(code) > 0 do delete(code)
    testing.expect(t, ok)
    testing.expect_value(t, code, "4/0AX4XfWh-abc_123")
}

@(test)
test_paste_falha_quando_nada_e_colado :: proc(t: ^testing.T) {
    // EOF/timeout no terminal: o fluxo tem que terminar, não ficar pendurado.
    code, ok := mcp.authorize_by_paste("https://exemplo/auth", "s", reader_vazio)
    defer if len(code) > 0 do delete(code)
    testing.expect(t, !ok)
}

// --- ownership de memória: MCP ---
//
// RFC 006 §3.6/§3.9: o decode e o destroy da mensagem JSON-RPC usam o MESMO
// alocador, e `server_last_error`/`dead_reason` são cópias que o `Server`
// libera no destroy. Os testes usam um tracking allocator explícito: um
// `delete` no alocador errado aparece como memória não liberada (ou "bad
// free") e um vazamento aparece em `current_memory_allocated`.

@(test)
test_mcp_rpc_message_destroy_usa_alocador_do_decode :: proc(t: ^testing.T) {
    track: mem.Tracking_Allocator
    mem.tracking_allocator_init(&track, context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    alloc := mem.tracking_allocator(&track)

    line := `{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"ok"}],"isError":false}}`
    msg, decoded := mcp.rpc_decode(line, alloc)
    testing.expect(t, decoded, "mensagem válida deveria decodificar")
    if !decoded do return

    // Sem o alocador explícito, o destroy libera com o alocador do contexto
    // (outro heap) e o tracking acusa memória pendente.
    mcp.rpc_message_destroy(&msg, alloc)

    testing.expect_value(t, track.current_memory_allocated, i64(0))
    testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_mcp_last_error_e_dead_reason_sao_do_servidor :: proc(t: ^testing.T) {
    track: mem.Tracking_Allocator
    mem.tracking_allocator_init(&track, context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    alloc := mem.tracking_allocator(&track)

    orig := context.allocator
    context.allocator = alloc
    defer context.allocator = orig

    s := new(mcp.Server)
    s.allocator = alloc
    s.last_error = strings.clone("erro transitório", alloc)
    s.dead_reason = strings.clone("servidor morreu", alloc)

    // `server_last_error` devolve cópia: liberar uma não invalida a outra.
    first := mcp.server_last_error(s)
    second := mcp.server_last_error(s)
    testing.expect_value(t, first, "erro transitório")
    testing.expect_value(t, second, "erro transitório")
    delete(first, alloc)
    testing.expect_value(t, second, "erro transitório")
    delete(second, alloc)

    // O destroy libera `last_error` e `dead_reason` com o alocador do Server.
    mcp.server_destroy(s)

    testing.expect_value(t, track.current_memory_allocated, i64(0))
    testing.expect_value(t, len(track.allocation_map), 0)
}
