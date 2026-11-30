package mcp

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:net"
import "core:strings"
import "core:time"

// --- Fluxo completo + persistência de tokens ---
//
// `~/.agnt/config/oauth.json` guarda as credenciais por servidor:
//
// {
//   "servers": {
//     "figma": {
//       "access_token": "...", "refresh_token": "...", "token_type": "Bearer",
//       "scope": "mcp:connect", "expires_at": 1764000000,
//       "client_id": "...", "client_secret": "", "token_endpoint": "https://...",
//       "resource": "https://mcp.figma.com/mcp"
//     }
//   }
// }

OAUTH_STORE_FILE :: "oauth.json"

// `AGNT_CONFIG_DIR` permite apontar a configuração para outro diretório
// (testes, perfis separados). O padrão continua `~/.agnt/config`.
config_dir :: proc(allocator := context.allocator) -> string {
    if custom, has := os.lookup_env_alloc("AGNT_CONFIG_DIR", context.temp_allocator); has && len(custom) > 0 {
        return strings.clone(custom, allocator)
    }
    home, _ := os.user_home_dir(context.temp_allocator)
    path, _ := filepath.join({home, ".agnt", "config"}, allocator)
    return path
}

oauth_store_path :: proc(allocator := context.allocator) -> string {
    dir := config_dir(context.temp_allocator)
    path, _ := filepath.join({dir, OAUTH_STORE_FILE}, allocator)
    return path
}

// Carrega as credenciais salvas para um servidor (zero se não houver).
load_tokens :: proc(server_name: string) -> (tokens: OAuth_Tokens, ok: bool) {
    path := oauth_store_path(context.temp_allocator)
    data, read_err := os.read_entire_file(path, context.allocator)
    if read_err != nil do return {}, false
    defer delete(data)

    root, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
    if parse_err != nil do return {}, false
    defer value_destroy(root)

    root_obj, is_obj := root.(json.Object)
    if !is_obj do return {}, false

    servers_value, has := root_obj["servers"]
    if !has do return {}, false
    servers, is_obj2 := servers_value.(json.Object)
    if !is_obj2 do return {}, false

    entry_value, has_entry := servers[server_name]
    if !has_entry do return {}, false
    entry, is_entry := entry_value.(json.Object)
    if !is_entry do return {}, false

    tokens.access_token = json_string_field(entry, "access_token")
    tokens.refresh_token = json_string_field(entry, "refresh_token")
    tokens.token_type = json_string_field(entry, "token_type")
    tokens.scope = json_string_field(entry, "scope")
    tokens.client_id = json_string_field(entry, "client_id")
    tokens.client_secret = json_string_field(entry, "client_secret")
    tokens.token_endpoint = json_string_field(entry, "token_endpoint")
    tokens.resource = json_string_field(entry, "resource")

    if expires_value, has_exp := entry["expires_at"]; has_exp {
        if seconds, is_int := expires_value.(json.Integer); is_int {
            tokens.expires_at = i64(seconds)
        }
    }

    return tokens, len(tokens.access_token) > 0
}

// Grava (ou substitui) as credenciais de um servidor, preservando os demais.
// O arquivo é reescrito por inteiro e fica com permissão 0600.
save_tokens :: proc(server_name: string, tokens: ^OAuth_Tokens) -> bool {
    path := oauth_store_path(context.temp_allocator)

    // Objeto raiz existente (ou vazio). O JSON lido é nosso: transferimos o
    // sub-objeto `servers` para fora dele antes de destruir o resto.
    root_obj: json.Object
    if data, read_err := os.read_entire_file(path, context.allocator); read_err == nil {
        defer delete(data)
        if parsed, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true); parse_err == nil {
            if obj, is_obj := parsed.(json.Object); is_obj {
                root_obj = obj
            } else {
                value_destroy(parsed)
            }
        }
    }
    if root_obj == nil do root_obj = make(json.Object)
    defer delete(root_obj)

    servers_obj: json.Object
    if existing, has := root_obj["servers"]; has {
        if obj, is_obj := existing.(json.Object); is_obj {
            servers_obj = obj
        } else {
            value_destroy(existing)
        }
        take_key(&root_obj, "servers")
    }
    if servers_obj == nil do servers_obj = make(json.Object)
    defer delete(servers_obj)

    // A chave e o valor de um map NÃO são liberados por `delete(entry)`:
    // `delete` num map só devolve a tabela. Cada entrada precisa destruir a
    // própria chave e o próprio valor — era o que o leak detector acusava
    // nas linhas seguintes (34 a 44 bytes por campo).
    entry := make(json.Object)
    defer delete(entry)
    defer for k, v in entry {
        delete(k)
        value_destroy(v)
    }
    entry[strings.clone("access_token")] = json.String(strings.clone(tokens.access_token))
    if len(tokens.refresh_token) > 0 do entry[strings.clone("refresh_token")] = json.String(strings.clone(tokens.refresh_token))
    if len(tokens.token_type) > 0 do entry[strings.clone("token_type")] = json.String(strings.clone(tokens.token_type))
    if len(tokens.scope) > 0 do entry[strings.clone("scope")] = json.String(strings.clone(tokens.scope))
    if len(tokens.client_id) > 0 do entry[strings.clone("client_id")] = json.String(strings.clone(tokens.client_id))
    if len(tokens.client_secret) > 0 do entry[strings.clone("client_secret")] = json.String(strings.clone(tokens.client_secret))
    if len(tokens.token_endpoint) > 0 do entry[strings.clone("token_endpoint")] = json.String(strings.clone(tokens.token_endpoint))
    if len(tokens.resource) > 0 do entry[strings.clone("resource")] = json.String(strings.clone(tokens.resource))
    if tokens.expires_at > 0 do entry[strings.clone("expires_at")] = json.Integer(tokens.expires_at)

    // Substitui a entrada anterior, se houver. A chave vem DEPOIS do valor:
    // `value_destroy` só mexe no valor, e `take_key` libera a chave antiga.
    if previous, had := servers_obj[server_name]; had {
        value_destroy(previous)
        take_key(&servers_obj, server_name)
    }
    // A chave nova do map é liberada só quando `servers_obj` for destruído;
    // `delete(servers_obj)` sozinho não libera chaves nem valores.
    servers_obj[strings.clone(server_name)] = json.Value(entry)

    root_obj[strings.clone("servers")] = json.Value(servers_obj)

    body, marshal_err := json.marshal(json.Value(root_obj))
    if marshal_err != nil do return false
    defer delete(body)

    dir := filepath.dir(path)
    os.make_directory(dir)
    if write_err := os.write_entire_file(path, body); write_err != nil {
        fmt.printf("[OAuth] falha ao salvar tokens em %s: %v\n", path, write_err)
        return false
    }
    os.chmod(path, os.Permissions{.Read_User, .Write_User})
    return true
}

// Remove a chave do map sem destruir a chave nem o valor: a posse passa a
// quem chamou (usado para transferir sub-objetos entre `Value`s).
take_key :: proc(obj: ^json.Object, key: string) {
    found := ""
    for k in obj^ {
        if k == key {
            found = k
            break
        }
    }
    if len(found) == 0 do return

    delete_key(obj, key)
    // A chave antiga era do map; liberamos agora que ninguém mais a usa.
    delete(found)
}

// --- fluxo interativo ---

// Descobre o authorization server de um endpoint MCP e roda o Authorization
// Code + PKCE, abrindo o navegador. Devolve as credenciais prontas.
// `fallback_client_id`/`fallback_client_secret` vêm do `mcp.json`
// (`oauth_client_id`/`oauth_client_secret`): servidores como o Figma remoto
// não aceitam registro dinâmico e exigem um client pré-registrado.
oauth_authorize :: proc(server_name: string, server_url: string, fallback_client_id: string = "", fallback_client_secret: string = "") -> (tokens: OAuth_Tokens, ok: bool) {
    // 1) metadados do recurso: tenta o header do 401 primeiro.
    resource_metadata_url := ""
    probe, sent := http_request(Http_Request {
        method = "POST",
        url    = server_url,
        body   = `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"agnt","version":"0.1"}}}`,
        max_time = "20",
    })
    if sent {
        defer http_response_destroy(&probe)
        if probe.status == 401 {
            if header := http_header(&probe, "www-authenticate"); len(header) > 0 {
                resource_metadata_url = parse_resource_metadata_url(header)
            }
        }
    }

    issuer := ""
    if len(resource_metadata_url) > 0 {
        issuer = discover_auth_server_from_resource(resource_metadata_url)
        delete(resource_metadata_url)
    }
    if len(issuer) == 0 {
        for candidate in resource_metadata_candidates(server_url) {
            issuer = discover_auth_server_from_resource(candidate)
            if len(issuer) > 0 do break
        }
    }
    if len(issuer) == 0 {
        // Último recurso: o próprio host do servidor como issuer.
        scheme_end := strings.index(server_url, "://")
        host := url_host(server_url)
        if scheme_end >= 0 do issuer = strings.clone(server_url[:scheme_end + 3 + len(host)])
    }
    defer if len(issuer) > 0 do delete(issuer)
    if len(issuer) == 0 {
        fmt.println("[OAuth] não foi possível descobrir o authorization server")
        return {}, false
    }

    // 2) metadados do authorization server.
    meta, meta_ok := fetch_auth_metadata(issuer)
    if !meta_ok {
        fmt.printf("[OAuth] metadados de autorização indisponíveis em %s\n", issuer)
        return {}, false
    }
    defer auth_metadata_destroy(&meta)

    redirect_uri := fmt.tprintf("http://127.0.0.1:%d%s", oauth_callback_port(), OAUTH_CALLBACK_PATH)
    scope := len(meta.scopes_supported) > 0 ? strings.join(meta.scopes_supported, " ") : ""

    // 3) cliente: reaproveita o salvo, registra um novo se preciso.
    previous, had_previous := load_tokens(server_name)
    client_id := ""
    client_secret := ""
    if had_previous {
        client_id = strings.clone(previous.client_id)
        client_secret = strings.clone(previous.client_secret)
    }
    oauth_tokens_destroy(&previous)

    if len(client_id) == 0 && len(fallback_client_id) > 0 {
        client_id = strings.clone(fallback_client_id)
        if len(fallback_client_secret) > 0 do client_secret = strings.clone(fallback_client_secret)
        fmt.printf("[OAuth] usando client pré-registrado da configuração: %s\n", client_id)
    }

    if len(client_id) == 0 {
        new_id, new_secret, registered := register_client(meta.registration_endpoint, redirect_uri, scope)
        if registered {
            client_id = new_id
            client_secret = new_secret
            fmt.printf("[OAuth] cliente registrado: %s\n", client_id)
        }
    }
    if len(client_id) == 0 {
        fmt.printf("[OAuth] o servidor '%s' exige um client_id próprio e não aceita registro dinâmico.\n", server_name)
        fmt.println("[OAuth] configure 'oauth_client_id' (e 'oauth_client_secret', se houver) no mcp.json.")
        return {}, false
    }
    defer delete(client_id)
    defer if len(client_secret) > 0 do delete(client_secret)

    // 4) Authorization Code + PKCE.
    verifier := random_url_token(48)
    defer delete(verifier)
    challenge := pkce_challenge(verifier)
    defer delete(challenge)
    state := random_url_token(24)
    defer delete(state)

    auth_params: [dynamic][2]string
    defer delete(auth_params)
    auth_params_init: [][2]string = {
        {"response_type", "code"},
        {"client_id", client_id},
        {"redirect_uri", redirect_uri},
        {"state", state},
        {"code_challenge", challenge},
        {"code_challenge_method", "S256"},
        {"resource", server_url},
    }
    append(&auth_params, ..auth_params_init)
    if len(scope) > 0 do append(&auth_params, [2]string{"scope", scope})

    // `tprintf` usa o TEMP allocator: `delete` nele é bad free (era o que o
    // leak detector acusava 2x nesta linha). `aprintf` devolve memória do heap.
    encoded := form_urlencode(auth_params[:])
    defer delete(encoded)
    auth_url := fmt.aprintf("%s?%s", meta.authorization_endpoint, encoded)
    defer delete(auth_url)

    // Listener primeiro, navegador depois: o redirect chega na hora.
    listener, listening := oauth_callback_listen()
    if !listening do return {}, false
    defer net.close(listener)

    fmt.println("[OAuth] Autorize o Agnt no navegador:")
    fmt.printf("        %s\n", auth_url)
    if open_err := open_in_browser(auth_url); open_err != nil {
        fmt.println("[OAuth] abra o endereço acima manualmente.")
    }

    code, got_code := wait_for_callback(listener, state)
    if !got_code do return {}, false
    defer delete(code)

    exchanged_tokens, exchanged := token_request(meta.token_endpoint, [][2]string{
        {"grant_type", "authorization_code"},
        {"code", code},
        {"redirect_uri", redirect_uri},
        {"code_verifier", verifier},
    }, client_id, client_secret, server_url)
    if !exchanged {
        fmt.println("[OAuth] falha ao trocar o código por token")
        return {}, false
    }
    tokens = exchanged_tokens

    tokens.client_id = strings.clone(client_id)
    if len(client_secret) > 0 do tokens.client_secret = strings.clone(client_secret)
    tokens.token_endpoint = strings.clone(meta.token_endpoint)
    tokens.resource = strings.clone(server_url)

    if save_tokens(server_name, &tokens) {
        fmt.println("[OAuth] tokens salvos em ~/.agnt/config/oauth.json")
    }
    return tokens, true
}

// Renova o access token com o refresh token.
oauth_refresh :: proc(server_name: string, tokens: ^OAuth_Tokens) -> bool {
    if len(tokens.refresh_token) == 0 do return false

    token_endpoint := tokens.token_endpoint
    if len(token_endpoint) == 0 {
        fmt.printf("[OAuth] '%s' não tem token_endpoint salvo; refaça a autorização\n", server_name)
        return false
    }

    fresh, ok := token_request(token_endpoint, [][2]string{
        {"grant_type", "refresh_token"},
        {"refresh_token", tokens.refresh_token},
    }, tokens.client_id, tokens.client_secret, tokens.resource)
    if !ok {
        fmt.printf("[OAuth] refresh falhou para '%s'; refaça a autorização\n", server_name)
        return false
    }

    // Servidores podem não devolver novo refresh token: mantém o antigo.
    if len(fresh.refresh_token) == 0 do fresh.refresh_token = strings.clone(tokens.refresh_token)
    if len(fresh.client_id) == 0 do fresh.client_id = strings.clone(tokens.client_id)
    if len(fresh.client_secret) == 0 do fresh.client_secret = strings.clone(tokens.client_secret)
    if len(fresh.token_endpoint) == 0 do fresh.token_endpoint = strings.clone(tokens.token_endpoint)
    if len(fresh.resource) == 0 do fresh.resource = strings.clone(tokens.resource)

    oauth_tokens_destroy(tokens)
    tokens^ = fresh
    if !save_tokens(server_name, tokens) {
        // Não invalida o token recém-obtido, mas o usuário precisa saber que
        // precisará autorizar de novo depois de reiniciar.
        fmt.printf("[OAuth] Aviso: não foi possível salvar o token renovado de '%s'\n", server_name)
    }
    fmt.printf("[OAuth] token renovado para '%s'\n", server_name)
    return true
}

// Token válido, renovando se estiver perto de expirar (margem de 60 s).
oauth_valid_access_token :: proc(server_name: string, tokens: ^OAuth_Tokens) -> bool {
    if len(tokens.access_token) == 0 {
        return false
    }
    if tokens.expires_at > 0 {
        remaining := tokens.expires_at - time.to_unix_seconds(time.now())
        if remaining < 60 {
            return oauth_refresh(server_name, tokens)
        }
    }
    return true
}

// Abre uma URL no navegador padrão (melhor esforço).
//
// Usa `process_start` e não espera: o `xdg-open` costuma bloquear até o
// navegador terminar e, enquanto isso, o listener do callback precisa
// continuar atendendo. Sem `process_exec` (que captura os pipes e trava
// justamente nesse cenário).
open_in_browser :: proc(url: string) -> (err: os.Error) {
    // `AGNT_OAUTH_BROWSER` permite trocar o comando (testes, ambientes sem
    // xdg-open, navegadores específicos): recebe a URL como único argumento.
    if custom, has := os.lookup_env_alloc("AGNT_OAUTH_BROWSER", context.temp_allocator); has && len(custom) > 0 {
        argv := []string{custom, url}
        _, start_err := os.process_start(os.Process_Desc{command = argv})
        if start_err == nil do return nil
    }

    commands := [][2]string {
        {"xdg-open", url},
        {"open", url},
    }
    for cmd in commands {
        argv := cmd
        _, start_err := os.process_start(os.Process_Desc{command = argv[:]})
        if start_err == nil do return nil
    }
    return os.General_Error.Not_Exist
}
