package tests

import "core:testing"
import "core:strings"
import "core:fmt"
import "core:mem"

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

@(test)
test_sse_unicode_escape :: proc(t: ^testing.T) {
    // Regressão: provedores serializam acentos como \uXXXX. Sem decodificar,
    // "Olá" aparecia na tela como "Ol\u00e1" — verificado nos binários antes e
    // depois da correção.
    c, ok := util.sse_extract_content(`{"delta":{"content":"Ol\u00e1, mundo"}}`)
    defer delete(c)
    testing.expect(t, ok)
    testing.expect_value(t, c, "Olá, mundo")

    // Acento agudo, cedilha, til.
    c2, _ := util.sse_extract_content(`{"delta":{"content":"a\u00e7\u00e3o"}}`)
    defer delete(c2)
    testing.expect_value(t, c2, "ação")

    // Par substituto (emoji fora do BMP): \uD83D\uDE00 é 😀
    c3, _ := util.sse_extract_content(`{"delta":{"content":"fim \ud83d\ude00!"}}`)
    defer delete(c3)
    testing.expect_value(t, c3, "fim 😀!")

    // Metade de par sozinha não pode virar byte inválido: fica como estava.
    c4, _ := util.sse_extract_content(`{"delta":{"content":"x\ud83dy"}}`)
    defer delete(c4)
    testing.expect(t, len(c4) > 0, "não devia falhar")

    // Escapes normais continuam funcionando.
    c5, _ := util.sse_extract_content(`{"delta":{"content":"a\"b\\c\/d"}}`)
    defer delete(c5)
    testing.expect_value(t, c5, "a\"b\\c/d")
}

@(test)
test_sse_acumula_tool_calls_fragmentados :: proc(t: ^testing.T) {
    a: util.SSE_Accumulator
    defer util.sse_destroy(&a)

    stream := `data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read_file","arguments":"{\"path\":"}}]}}]}

data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"notas.md\"}"}}]}}]}

data: {"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_2","type":"function","function":{"name":"run_shell_command","arguments":"{\"command\":\"echo ok\"}"}}]}}]}

data: [DONE]

`
    text, done := util.sse_feed(&a, transmute([]byte)stream)
    defer delete(text)
    testing.expect_value(t, text, "")
    testing.expect(t, done)
    testing.expect_value(t, len(a.tool_calls), 2)

    if len(a.tool_calls) == 2 {
        testing.expect_value(t, strings.to_string(a.tool_calls[0].id), "call_1")
        testing.expect_value(t, strings.to_string(a.tool_calls[0].name), "read_file")
        testing.expect_value(t, strings.to_string(a.tool_calls[0].arguments), `{"path":"notas.md"}`)

        testing.expect_value(t, strings.to_string(a.tool_calls[1].id), "call_2")
        testing.expect_value(t, strings.to_string(a.tool_calls[1].name), "run_shell_command")
        testing.expect_value(t, strings.to_string(a.tool_calls[1].arguments), `{"command":"echo ok"}`)
    }
}

// RFC 006 §3.8: o bloco de limpeza do `Chunk_Obj` existe mesmo quando o
// `json.unmarshal` falha no meio. Um evento com `tool_calls` parcialmente
// válido já alocou strings e arrays; sem o `defer` registrado antes do parse,
// essas alocações ficam para o próximo poll — num daemon, para sempre.
@(test)
test_sse_erro_parcial :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)

	a: util.SSE_Accumulator
	// O segundo item de `choices` é um inteiro: o primeiro já foi decodificado
	// (com id/type/name/arguments alocados) quando o unmarshal falha.
	payload := `data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read_file","arguments":"{}"}}]}}, 123]}` + "\n\n"
	text, done := util.sse_feed(&a, transmute([]byte)payload)
	testing.expect(t, !done)
	testing.expect_value(t, text, "")
	delete(text)
	util.sse_destroy(&a)

	context.allocator = orig

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}
