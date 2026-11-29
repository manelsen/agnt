package tests

import "core:testing"
import "core:strings"
import "core:fmt"

import tools "../src/adapters/tools"

decode_one :: proc(entity: string) -> (out: string, ok: bool) {
    sb := strings.builder_make()
    ok = tools.decode_entity(&sb, entity)
    if ok do out = strings.clone(strings.to_string(sb))
    strings.builder_destroy(&sb)
    return
}

@(test)
test_decode_entity_named :: proc(t: ^testing.T) {
    cases := [?][2]string{
        {"amp", "&"}, {"lt", "<"}, {"gt", ">"}, {"quot", "\""}, {"nbsp", " "},
        {"hellip", "..."}, {"copy", "(c)"},
    }
    for c in cases {
        got, ok := decode_one(c[0])
        testing.expect(t, ok, fmt.tprintf("entidade %q deveria ser reconhecida", c[0]))
        testing.expect_value(t, got, c[1])
        delete(got)
    }

    _, ok := decode_one("nao_existe")
    testing.expect(t, !ok, "entidade desconhecida não deve ser reconhecida")
}

@(test)
test_decode_entity_numeric :: proc(t: ^testing.T) {
    got, ok := decode_one("#39")
    testing.expect(t, ok)
    testing.expect_value(t, got, "'")
    delete(got)

    got2, ok2 := decode_one("#x48")
    testing.expect(t, ok2)
    testing.expect_value(t, got2, "H")
    delete(got2)

    // Codepoints inválidos não escrevem nada nem reportam sucesso.
    _, bad := decode_one("#0")
    testing.expect(t, !bad, "codepoint 0 deve ser recusado")

    _, too_big := decode_one("#x110000")
    testing.expect(t, !too_big, "codepoint acima de 0x10FFFF deve ser recusado")

    _, not_number := decode_one("#zzz")
    testing.expect(t, !not_number, "número inválido deve ser recusado")

    // Fora do BMP, mas válido: deve virar UTF-8 de verdade.
    emoji, emoji_ok := decode_one("#x1F528")
    testing.expect(t, emoji_ok)
    testing.expect_value(t, emoji, "🔨")
    delete(emoji)
}

@(test)
test_html_to_text_remove_tags :: proc(t: ^testing.T) {
    html := "<html><body><h1>Titulo</h1><p>Paragrafo com <b>negrito</b>.</p></body></html>"
    out := tools.html_to_text(html)
    defer delete(out)

    testing.expect(t, strings.contains(out, "Titulo"), fmt.tprintf("saida: %q", out))
    testing.expect(t, strings.contains(out, "Paragrafo com negrito."), fmt.tprintf("saida: %q", out))
    testing.expect(t, !strings.contains(out, "<"), "não deve sobrar tag na saída")
}

@(test)
test_html_to_text_remove_script_style :: proc(t: ^testing.T) {
    html := `<html><head><style>body{color:red}</style></head><body>
        <script>var x = 1 < 2;</script><p>Conteudo real</p></body></html>`
    out := tools.html_to_text(html)
    defer delete(out)

    testing.expect(t, strings.contains(out, "Conteudo real"), fmt.tprintf("saida: %q", out))
    testing.expect(t, !strings.contains(out, "var x"), "script deve ser removido")
    testing.expect(t, !strings.contains(out, "color:red"), "style deve ser removido")
}

@(test)
test_html_to_text_entities :: proc(t: ^testing.T) {
    html := "<p>A &amp; B &lt; C &#39;aspas&#39;</p>"
    out := tools.html_to_text(html)
    defer delete(out)

    testing.expect(t, strings.contains(out, "A & B < C 'aspas'"), fmt.tprintf("saida: %q", out))
}

@(test)
test_html_to_text_sem_quebra_de_buffer :: proc(t: ^testing.T) {
    // Regressão: um double-free aqui produzia bytes NUL no resultado.
    sb := strings.builder_make()
    for i in 0 ..< 2000 {
        fmt.sbprintf(&sb, "<p>linha %d</p>", i)
    }
    html := strings.clone(strings.to_string(sb))
    strings.builder_destroy(&sb)
    defer delete(html)

    out := tools.html_to_text(html)
    defer delete(out)

    testing.expect(t, len(out) > 0)
    for b in transmute([]byte)out {
        testing.expectf(t, b != 0, "resultado contém byte NUL")
        if b == 0 do break
    }
    testing.expect(t, strings.contains(out, "linha 1999"), "conteúdo final deve estar presente")
}

@(test)
test_html_to_text_malformado :: proc(t: ^testing.T) {
    // Entradas truncadas não devem travar nem vazar lixo.
    inputs := [?]string{
        "<p>sem fechamento",
        "<div class=\"x",
        "<!-- comentario sem fim",
        "",
        "&amp",
        "<a href='x'>link",
    }
    for in_html in inputs {
        // O contrato aqui é "não travar e não devolver lixo", não "sempre
        // produzir texto": uma entrada sem conteúdo visível pode dar vazio.
        out := tools.html_to_text(in_html)
        for b in transmute([]byte)out {
            testing.expectf(t, b != 0, "entrada %q produziu byte NUL", in_html)
            if b == 0 do break
        }
        delete(out)
    }
}

@(test)
test_collapse_whitespace :: proc(t: ^testing.T) {
    out := tools.collapse_whitespace("  a   b \n\n\n c\t\td  ")
    defer delete(out)
    testing.expect_value(t, out, "a b\nc d")
}

@(test)
test_url_encode_decode :: proc(t: ^testing.T) {
    enc := tools.url_encode("odin lang & cia")
    defer delete(enc)
    testing.expect_value(t, enc, "odin+lang+%26+cia")

    dec := tools.url_decode("https%3A%2F%2Fodin-lang.org%2F%3Fa%3D1%26b%3D2")
    defer delete(dec)
    testing.expect_value(t, dec, "https://odin-lang.org/?a=1&b=2")

    // Percent-encoding inválido não deve estourar.
    bad := tools.url_decode("abc%")
    defer delete(bad)
    testing.expect(t, len(bad) > 0)
}
