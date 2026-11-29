package tests

import "core:testing"
import "core:strings"
import "core:fmt"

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
