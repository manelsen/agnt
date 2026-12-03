package tests

import "core:testing"
import "core:strings"

import channels "../src/adapters/channels"

@(test)
test_telegram_html_escapa_texto :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_HTML("a < b & c > d")
    defer delete(out)
    testing.expect_value(t, out, "a &lt; b &amp; c &gt; d")
}

@(test)
test_telegram_html_inline :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_HTML("**bold** *it* ~~riscado~~")
    defer delete(out)
    testing.expect_value(t, out, "<b>bold</b> <i>it</i> <s>riscado</s>")
}

@(test)
test_telegram_html_code_e_fence :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_HTML("`a<b`")
    defer delete(out)
    testing.expect_value(t, out, "<code>a&lt;b</code>")

    out2 := channels.Markdown_To_Telegram_HTML("```\n<b>x</b>\n```")
    defer delete(out2)
    testing.expect_value(t, out2, "<pre>&lt;b&gt;x&lt;/b&gt;</pre>")
}

@(test)
test_telegram_html_link_escapa_atributo :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_HTML(`[x](https://e.com/?a=1&b=2)`)
    defer delete(out)
    testing.expect_value(t, out, `<a href="https://e.com/?a=1&amp;b=2">x</a>`)

    out2 := channels.Markdown_To_Telegram_HTML(`[x](https://e.com/"q")`)
    defer delete(out2)
    testing.expect_value(t, out2, `<a href="https://e.com/&quot;q&quot;">x</a>`)
}

@(test)
test_telegram_html_link_inseguro_vira_texto :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_HTML(`[x](javascript:alert(1))`)
    defer delete(out)
    testing.expect_value(t, out, "x")
}

@(test)
test_telegram_html_heading_e_quote_sem_tags_invalidas :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_HTML("# Título\n> linha <b>\n> segunda")
    defer delete(out)
    testing.expect_value(t, out, "<b>Título</b>\n<blockquote>linha &lt;b&gt;\nsegunda</blockquote>")
    testing.expect(t, !strings.contains(out, "<h1>"), "HTML do Telegram não aceita h1")
}

@(test)
test_telegram_html_nao_deixa_html_cru :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_HTML(`<script>alert(1)</script>`)
    defer delete(out)
    testing.expect_value(t, out, "&lt;script&gt;alert(1)&lt;/script&gt;")
}

@(test)
test_telegram_html_identificador_com_underscore :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_HTML("foo_bar_baz e __init__")
    defer delete(out)
    testing.expect_value(t, out, "foo_bar_baz e <b>init</b>")
}

@(test)
test_telegram_html_negrito_e_italico_triplo :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_HTML("***x***")
    defer delete(out)
    testing.expect_value(t, out, "<b><i>x</i></b>")
}

@(test)
test_telegram_html_fence_preserva_quebra :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_HTML("```\ncodigo\n```\ndepois")
    defer delete(out)
    testing.expect_value(t, out, "<pre>codigo</pre>\ndepois")
}

@(test)
test_telegram_html_tabela_regular_achata :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_HTML("| A | B |\n|---|---|\n| 1 | 2 |")
    defer delete(out)
    testing.expect_value(t, out, "A • B\n1 • 2\n")
}

@(test)
test_telegram_rich_tabela_html :: proc(t: ^testing.T) {
    out := channels.Markdown_To_Telegram_Rich_HTML("| A | B |\n|---|---|\n| **1** | `2` |")
    defer delete(out)
    testing.expect_value(t, out, "<table><tr><th>A</th><th>B</th></tr><tr><td><b>1</b></td><td><code>2</code></td></tr></table>")
}
