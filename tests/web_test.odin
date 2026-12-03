package tests

import "core:testing"
import "core:mem"
import "core:strings"
import "core:fmt"
import "core:os"

import agnt_ports "../src/agnt_ports"
import tools "../src/adapters/tools"
import providers "../src/adapters/providers"

// Amostra reduzida de uma página de resultados do DuckDuckGo (HTML version).
DDG_SAMPLE :: `<div class="result results_links">
  <div class="links_main links_deep result__body">
    <h2 class="result__title">
      <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fodin-lang.org%2F&rut=abc">Odin <b>Programming</b> Language</a>
    </h2>
    <a class="result__snippet" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fodin-lang.org%2F">Odin is a general-purpose language with a focus on high-performance.</a>
  </div>
</div>
<div class="result results_links">
  <div class="links_main links_deep result__body">
    <h2 class="result__title">
      <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fgithub.com%2Fodin-lang%2FOdin&rut=def">GitHub - odin-lang/Odin</a>
    </h2>
    <a class="result__snippet" href="x">Odin compiler &amp; runtime - 9k stars.</a>
  </div>
</div>`

@(test)
test_extract_search_results_extrai_titulo_url_snippet :: proc(t: ^testing.T) {
    out, ok := tools.extract_search_results(DDG_SAMPLE)
    testing.expect(t, ok, "deveria extrair resultados")
    defer delete(out)

    testing.expect(t, strings.contains(out, "1. Odin Programming Language"), fmt.tprintf("saida: %q", out))
    testing.expect(t, strings.contains(out, "URL: https://odin-lang.org/"), fmt.tprintf("saida: %q", out))
    testing.expect(t, strings.contains(out, "general-purpose language"), fmt.tprintf("saida: %q", out))

    testing.expect(t, strings.contains(out, "2. GitHub - odin-lang/Odin"), fmt.tprintf("saida: %q", out))
    testing.expect(t, strings.contains(out, "URL: https://github.com/odin-lang/Odin"), fmt.tprintf("saida: %q", out))
    // Entidades do snippet devem ser decodificadas.
    testing.expect(t, strings.contains(out, "compiler & runtime"), fmt.tprintf("saida: %q", out))

    testing.expect(t, !strings.contains(out, "uddg="), "redirecionador não deve vazar para o resultado")
}

@(test)
test_extract_search_results_sem_resultados :: proc(t: ^testing.T) {
    out, ok := tools.extract_search_results("<html><body>Nada aqui</body></html>")
    testing.expect(t, !ok, "página sem resultados não deve reportar sucesso")
    testing.expect_value(t, out, "")
}

@(test)
test_extract_search_results_html_truncado :: proc(t: ^testing.T) {
    // Regressão: um laço que não avançava travava o processo.
    sample := DDG_SAMPLE
    truncated := sample[:strings.index(sample, "GitHub - odin")]
    out, ok := tools.extract_search_results(truncated)
    testing.expect(t, ok)
    testing.expect(t, len(out) > 0)
    delete(out)
}

@(test)
test_clean_search_url :: proc(t: ^testing.T) {
    got := tools.clean_search_url("//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fa%3Fb%3D1%26c%3D2&rut=zz")
    defer delete(got)
    testing.expect_value(t, got, "https://example.com/a?b=1&c=2")

    plain := tools.clean_search_url("https://example.com/")
    defer delete(plain)
    testing.expect_value(t, plain, "https://example.com/")
}

@(test)
test_models_url_for :: proc(t: ^testing.T) {
    cases := [?][2]string{
        {"https://api.groq.com/openai/v1/chat/completions", "https://api.groq.com/openai/v1/models"},
        {"http://localhost:1234/v1/chat/completions", "http://localhost:1234/v1/models"},
        {"https://api.example.com/v1", "https://api.example.com/v1/models"},
        {"https://api.example.com/v1/", "https://api.example.com/v1/models"},
        {"https://api.example.com/v1/models", "https://api.example.com/v1/models"},
    }
    for c in cases {
        got := providers.models_url_for(c[0])
        defer delete(got)
        testing.expect_value(t, got, c[1])
    }
}

// --- Ownership do web_fetch em erro ---
//
// `web_fetch` faz `json.unmarshal` na URL e, quando o curl falha, retorna sem
// liberar o `stdout`/`stderr` que o `process_exec` alocou. Um destino local
// fechado (porta 1) faz a falha em milissegundos, sem depender de rede.
@(test)
test_web_fetch_libera_em_erro :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig

	data := tools.Web_Tool_Data{ workspace_path = "/tmp/agnt_web_fetch_erro" }
	res := tools.web_fetch_exec(&data, `{"url":"http://127.0.0.1:1/"}`)
	testing.expect(t, !res.success)
	agnt_ports.tool_result_destroy(&res)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// `web_fetch` roda `curl` no host, fora do bwrap. `file://` leria arquivos
// do host; a validação de esquema tem que recusar antes de executar o curl.
@(test)
test_web_fetch_rejeita_esquema_fora_de_http :: proc(t: ^testing.T) {
	data := tools.Web_Tool_Data{ workspace_path = "/tmp/agnt_web_fetch_esquema" }
	res := tools.web_fetch_exec(&data, `{"url":"file:///etc/hostname"}`)
	testing.expect(t, !res.success)
	testing.expect(t, strings.contains(res.error, "http:// ou https://"))
	agnt_ports.tool_result_destroy(&res)
}

@(test)
test_web_fetch_rejeita_host_local_e_privado :: proc(t: ^testing.T) {
	data := tools.Web_Tool_Data{ workspace_path = "/tmp/agnt_web_fetch_ssrf" }
	urls := [?]string{
		`http://localhost/`,
		`http://127.0.0.1/`,
		`http://192.168.0.1/`,
		`http://169.254.169.254/latest/meta-data/`,
		`http://[::1]/`,
	}
	for url in urls {
		args := fmt.aprintf(`{{"url":%q}}`, url)
		res := tools.web_fetch_exec(&data, args)
		delete(args)
		testing.expectf(t, !res.success, "deveria recusar %s", url)
		testing.expect(t, strings.contains(res.error, "local/privada"))
		agnt_ports.tool_result_destroy(&res)
	}
}

// --- Ownership do web_search em erro ---
//
// O caminho de erro da busca já libera `stdout`/`stderr`, mas as strings
// decodificadas por `json.unmarshal` ficam. Um proxy local fechado faz o curl
// falhar em milissegundos, sem consultar a rede.
@(test)
test_web_search_libera_argumentos_em_erro :: proc(t: ^testing.T) {
	saved_https, had_https := os.lookup_env("https_proxy", context.temp_allocator)
	saved_http, had_http := os.lookup_env("http_proxy", context.temp_allocator)
	defer {
		if had_https {
			os.set_env("https_proxy", saved_https)
		} else {
			os.unset_env("https_proxy")
		}
		if had_http {
			os.set_env("http_proxy", saved_http)
		} else {
			os.unset_env("http_proxy")
		}
	}
	os.set_env("https_proxy", "http://127.0.0.1:1")
	os.set_env("http_proxy", "http://127.0.0.1:1")

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig

	data := tools.Web_Tool_Data{}
	res := tools.web_search_exec(&data, `{"query":"odin"}`)
	testing.expect(t, !res.success)
	agnt_ports.tool_result_destroy(&res)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// --- Destruição das tools web ---
@(test)
test_web_tools_destroy_libera_data_e_array :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig

	web_tools := tools.make_web_tools("/tmp/agnt_web_destroy_ws")
	testing.expect(t, len(web_tools) > 0)

	tools.destroy_web_tools(&web_tools)
	testing.expect_value(t, len(web_tools), 0)
	tools.destroy_web_tools(&web_tools)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.bad_free_array), 0)
}
