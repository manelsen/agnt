package tests

import "core:testing"
import "core:strings"
import "core:fmt"

import util "../src/agnt_util"

@(test)
test_sse_extract_content :: proc(t: ^testing.T) {
    c, ok := util.sse_extract_content(`{"choices":[{"delta":{"content":"Olá"}}]}`)
    defer delete(c)
    testing.expect(t, ok)
    testing.expect_value(t, c, "Olá")

    // Escapes do JSON precisam ser desfeitos.
    nl, nl_ok := util.sse_extract_content(`{"delta":{"content":"linha1\nlinha2"}}`)
    defer delete(nl)
    testing.expect(t, nl_ok)
    testing.expect_value(t, nl, "linha1\nlinha2")

    quote, q_ok := util.sse_extract_content(`{"delta":{"content":"ele disse \"oi\""}}`)
    defer delete(quote)
    testing.expect(t, q_ok)
    testing.expect_value(t, quote, "ele disse \"oi\"")

    // Chunks que não são de conteúdo (ex.: role) não devem virar texto.
    role, role_ok := util.sse_extract_content(`{"delta":{"role":"assistant"}}`)
    defer delete(role)
    testing.expect(t, !role_ok)

    // `content: null` (comum no primeiro evento de tool call).
    null_text, null_ok := util.sse_extract_content(`{"delta":{"content":null}}`)
    defer delete(null_text)
    testing.expect(t, !null_ok)
}

@(test)
test_sse_feed_eventos_completos :: proc(t: ^testing.T) {
    a: util.SSE_Accumulator
    defer util.sse_destroy(&a)

    chunk := `data: {"choices":[{"delta":{"content":"Olá"}}]}

data: {"choices":[{"delta":{"content":", mundo"}}]}

`
    text, done := util.sse_feed(&a, transmute([]byte)chunk)
    defer delete(text)
    testing.expect_value(t, text, "Olá, mundo")
    testing.expect(t, !done)
}

@(test)
test_sse_feed_eventos_picados :: proc(t: ^testing.T) {
    a: util.SSE_Accumulator
    defer util.sse_destroy(&a)

    // O mesmo stream entregue byte a byte: cada pedaço pode cortar no meio de
    // um evento ou de um escape.
    stream := "data: {\"choices\":[{\"delta\":{\"content\":\"abc\"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"def\"}}]}\n\ndata: [DONE]\n\n"
    sb := strings.builder_make()
    defer strings.builder_destroy(&sb)
    done := false
    for i in 0 ..< len(stream) {
        text, d := util.sse_feed(&a, transmute([]byte)stream[i:i+1])
        strings.write_string(&sb, text)
        delete(text)
        if d do done = true
    }

    testing.expect_value(t, strings.to_string(sb), "abcdef")
    testing.expect(t, done, "marcador [DONE] deveria ser detectado")
}

@(test)
test_sse_feed_ignora_lixo :: proc(t: ^testing.T) {
    a: util.SSE_Accumulator
    defer util.sse_destroy(&a)

    chunk := `event: message
data: {"choices":[{"delta":{"role":"assistant"}}]}

: heartbeat

data: not-json

`
    text, done := util.sse_feed(&a, transmute([]byte)chunk)
    defer delete(text)
    testing.expect_value(t, text, "")
    testing.expect(t, !done)
}
