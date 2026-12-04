package tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import agnt_ports "../src/agnt_ports"
import agnt_util "../src/agnt_util"
import agnt_tools "../src/adapters/tools"

net_result_destroy :: proc(r: ^agnt_ports.Tool_Result) {
    if len(r.output) > 0 do delete(r.output)
    if len(r.error) > 0 do delete(r.error)
    r^ = {}
}

@(test)
test_net_allowlist_matching :: proc(t: ^testing.T) {
    testing.expect(t, agnt_tools.net_host_matches("api.example.com", "api.example.com"))
    testing.expect(t, agnt_tools.net_host_matches("*.example.com", "api.example.com"))
    testing.expect(t, agnt_tools.net_host_matches("*.example.com", "example.com"))
    testing.expect(t, !agnt_tools.net_host_matches("*.example.com", "evil-example.com"))
    testing.expect(t, agnt_tools.net_host_matches("*", "qualquer.coisa"))
    testing.expect(t, !agnt_tools.net_host_allowed([]string{"api.example.com"}, "outro.example.com"))
}

@(test)
test_net_env_allowlist :: proc(t: ^testing.T) {
    old, had := os.lookup_env("AGNT_NET_ALLOW", context.allocator)
    defer {
        if had { os.set_env("AGNT_NET_ALLOW", old); delete(old) } else { os.unset_env("AGNT_NET_ALLOW") }
    }

    os.set_env("AGNT_NET_ALLOW", "api.example.com,*.example.org")
    testing.expect(t, agnt_tools.net_env_allows("api.example.com"))
    testing.expect(t, agnt_tools.net_env_allows("x.example.org"))
    testing.expect(t, !agnt_tools.net_env_allows("example.net"))

    os.unset_env("AGNT_NET_ALLOW")
    testing.expect(t, agnt_tools.net_env_allows("example.net"), "sem allowlist, web_fetch mantém comportamento público")
}

@(test)
test_run_net_disabled_without_allowlist :: proc(t: ^testing.T) {
    data := agnt_tools.Net_Tool_Data{}
    res := agnt_tools.run_net_exec(&data, `{"url":"https://example.com/"}`)
    defer net_result_destroy(&res)
    testing.expect(t, !res.success)
    testing.expect(t, strings.contains(res.error, "AGNT_NET_ALLOW"))
}

@(test)
test_run_net_blocks_local_and_method :: proc(t: ^testing.T) {
    data := agnt_tools.Net_Tool_Data {
        config = {
            allowed = []string{"*"},
            methods = []string{"GET"},
            max_bytes = 1024,
            timeout = 1_000_000_000,
        },
    }
    local := agnt_tools.run_net_exec(&data, `{"url":"http://127.0.0.1:1/"}`)
    defer net_result_destroy(&local)
    testing.expect(t, !local.success)
    testing.expect(t, strings.contains(local.error, "SSRF"))

    bad_method := agnt_tools.run_net_exec(&data, `{"url":"https://example.com/","method":"DELETE"}`)
    defer net_result_destroy(&bad_method)
    testing.expect(t, !bad_method.success)
    testing.expect(t, strings.contains(bad_method.error, "não permitido"))
}

@(test)
test_net_auth_file_injects_header :: proc(t: ^testing.T) {
    path := "/tmp/agnt_net_auth_test.json"
    defer os.remove(path)
    content := `{"api.example.com":{"Authorization":"Bearer token-de-teste","X-API-Key":"chave"}}`
    _ = os.write_entire_file(path, content)

    headers := agnt_tools.net_auth_headers(path, "api.example.com")
    defer agnt_util.headers_destroy(&headers)

    testing.expect_value(t, len(headers), 2)
    found_auth := false
    for h in headers {
        if strings.equal_fold(h.name, "authorization") {
            found_auth = true
            testing.expect_value(t, h.value, "Bearer token-de-teste")
        }
    }
    testing.expect(t, found_auth)

    empty := agnt_tools.net_auth_headers(path, "outro.example.com")
    defer agnt_util.headers_destroy(&empty)
    testing.expect_value(t, len(empty), 0)
    _ = fmt.tprintf("")
}
