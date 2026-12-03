package agnt_util

import "core:encoding/json"
import "core:strings"

// Tool call acumulado incrementalmente via SSE (`choices[0].delta.tool_calls`).
SSE_Tool_Call :: struct {
    index:     int,
    id:        strings.Builder,
    type:      strings.Builder,
    name:      strings.Builder,
    arguments: strings.Builder,
}

// Acumulador de Server-Sent Events (formato do streaming da OpenAI).
//
// O HTTP não entrega "um evento por read": um read pode trazer vários eventos,
// meio evento, ou um evento partido em dois. Por isso o acumulador guarda o
// resto incompleto até a próxima leitura.
SSE_Accumulator :: struct {
    pending:    [dynamic]byte,
    tool_calls: [dynamic]SSE_Tool_Call,
}

sse_destroy :: proc(a: ^SSE_Accumulator) {
    delete(a.pending)
    for &tc in a.tool_calls {
        strings.builder_destroy(&tc.id)
        strings.builder_destroy(&tc.type)
        strings.builder_destroy(&tc.name)
        strings.builder_destroy(&tc.arguments)
    }
    delete(a.tool_calls)
}

// Consome o que chegou e devolve os campos `content` completos encontrados.
// `done` indica que o provedor enviou `[DONE]`.
//
// O retorno pertence ao chamador (liberar com `delete`).
sse_feed :: proc(a: ^SSE_Accumulator, chunk: []byte) -> (text: string, done: bool) {
    append(&a.pending, ..chunk)

    sb := strings.builder_make()
    consumed := 0

    data := a.pending[:]
    for {
        // Eventos são separados por uma linha em branco.
        sep := strings.index(string(data[consumed:]), "\n\n")
        if sep < 0 do break

        block := string(data[consumed : consumed + sep])
        consumed += sep + 2

        for line in strings.split_lines_iterator(&block) {
            if !strings.has_prefix(line, "data:") do continue
            payload := strings.trim_space(line[len("data:"):])
            if payload == "[DONE]" {
                done = true
                continue
            }
            if content, ok := sse_extract_content(payload); ok {
                strings.write_string(&sb, content)
                delete(content)
            }
            if strings.contains(payload, `"tool_calls"`) {
                sse_accumulate_tool_calls(a, payload)
            }
        }
    }

    if consumed > 0 {
        // Mantém apenas o resto incompleto para a próxima leitura.
        remaining := len(a.pending) - consumed
        if remaining > 0 {
            copy(a.pending[:], a.pending[consumed:])
        }
        resize(&a.pending, remaining)
    }

    return strings.to_string(sb), done
}

// Extrai o campo `delta.content` de um objeto JSON de streaming.
//
// Escrito à mão de propósito: o payload é pequeno e um parse incremental do
// core JSON exigiria manter estado entre leituras (o evento vem picado).
sse_extract_content :: proc(payload: string, allocator := context.allocator) -> (out: string, ok: bool) {
    idx := strings.index(payload, `"content"`)
    if idx < 0 do return "", false

    colon := strings.index_byte(payload[idx:], ':')
    if colon < 0 do return "", false
    rest := payload[idx + colon + 1:]
    rest = strings.trim_left_space(rest)

    if len(rest) == 0 || rest[0] != '"' do return "", false

    sb := strings.builder_make(allocator)
    i := 1
    for i < len(rest) {
        c := rest[i]
        if c == '\\' && i + 1 < len(rest) {
            esc := rest[i + 1]
            switch esc {
            case '"':  strings.write_byte(&sb, '"')
            case '\\': strings.write_byte(&sb, '\\')
            case 'n':  strings.write_byte(&sb, '\n')
            case 't':  strings.write_byte(&sb, '\t')
            case 'r':  strings.write_byte(&sb, '\r')
            case 'b':  strings.write_byte(&sb, '\b')
            case 'f':  strings.write_byte(&sb, '\f')
            case '/':  strings.write_byte(&sb, '/')
            case 'u': {
                // `\uXXXX`: provedores (OpenAI, Groq, vLLM) serializam acentos
                // assim. Sem decodificar, "Olá" virava "Ol\u00e1" na tela.
                if cp, size, read_ok := read_unicode_escape(rest[i:]); read_ok {
                    utf8_encode(&sb, cp)
                    i += size
                    continue
                }
                strings.write_byte(&sb, '\\')
                strings.write_byte(&sb, esc)
            }
            case:      strings.write_byte(&sb, '\\'); strings.write_byte(&sb, esc)
            }
            i += 2
            continue
        }
        if c == '"' {
            out = strings.clone(strings.to_string(sb), allocator)
            strings.builder_destroy(&sb)
            return out, true
        }
        strings.write_byte(&sb, c)
        i += 1
    }

    strings.builder_destroy(&sb)
    return "", false
}


// Lê `\uXXXX` (ou um par substituto `\uD83D\uDE00`) a partir de `text`, que
// começa na barra invertida. Devolve o code point, quantos bytes consumir e se
// deu certo.
read_unicode_escape :: proc(text: string) -> (cp: rune, size: int, ok: bool) {
    if len(text) < 6 || text[0] != '\\' || text[1] != 'u' do return 0, 0, false
    hi, hi_ok := hex4(text[2:6])
    if !hi_ok do return 0, 0, false

    // Par substituto UTF-16: duas unidades de 4 dígitos.
    if hi >= 0xD800 && hi <= 0xDBFF {
        if len(text) >= 12 && text[6] == '\\' && text[7] == 'u' {
            if lo, lo_ok := hex4(text[8:12]); lo_ok && lo >= 0xDC00 && lo <= 0xDFFF {
                cp = rune(0x10000 + (hi - 0xD800) * 0x400 + (lo - 0xDC00))
                return cp, 12, true
            }
        }
        // Metade de par sozinha: não há como representar; deixa como está.
        return 0, 0, false
    }
    if hi >= 0xDC00 && hi <= 0xDFFF do return 0, 0, false
    return rune(hi), 6, true
}

hex4 :: proc(text: string) -> (value: int, ok: bool) {
    if len(text) < 4 do return 0, false
    v := 0
    for i in 0..<4 {
        c := text[i]
        d := -1
        switch {
        case c >= '0' && c <= '9': d = int(c - '0')
        case c >= 'a' && c <= 'f': d = int(c - 'a') + 10
        case c >= 'A' && c <= 'F': d = int(c - 'A') + 10
        case: return 0, false
        }
        v = v * 16 + d
    }
    return v, true
}

// Codifica um code point em UTF-8 no builder.
utf8_encode :: proc(sb: ^strings.Builder, cp: rune) {
    v := u32(cp)
    switch {
    case v < 0x80:
        strings.write_byte(sb, byte(v))
    case v < 0x800:
        strings.write_byte(sb, byte(0xC0 | (v >> 6)))
        strings.write_byte(sb, byte(0x80 | (v & 0x3F)))
    case v < 0x10000:
        strings.write_byte(sb, byte(0xE0 | (v >> 12)))
        strings.write_byte(sb, byte(0x80 | ((v >> 6) & 0x3F)))
        strings.write_byte(sb, byte(0x80 | (v & 0x3F)))
    case:
        strings.write_byte(sb, byte(0xF0 | (v >> 18)))
        strings.write_byte(sb, byte(0x80 | ((v >> 12) & 0x3F)))
        strings.write_byte(sb, byte(0x80 | ((v >> 6) & 0x3F)))
        strings.write_byte(sb, byte(0x80 | (v & 0x3F)))
    }
}


// Acumula deltas de `choices[].delta.tool_calls` recebidos em um evento SSE.
// Cada campo (`id`, `type`, `function.name`, `function.arguments`) pode chegar
// fragmentado em vários eventos compartilhando o mesmo `index`.
sse_accumulate_tool_calls :: proc(a: ^SSE_Accumulator, payload: string) {
    Delta_Func :: struct {
        name:      string `json:"name"`,
        arguments: string `json:"arguments"`,
    }
    Delta_TC :: struct {
        index:    int        `json:"index"`,
        id:       string     `json:"id"`,
        type:     string     `json:"type"`,
        function: Delta_Func `json:"function"`,
    }
    Delta_Obj :: struct {
        tool_calls: []Delta_TC `json:"tool_calls"`,
    }
    Choice_Obj :: struct {
        delta: Delta_Obj `json:"delta"`,
    }
    Chunk_Obj :: struct {
        choices: []Choice_Obj `json:"choices"`,
    }

    chunk: Chunk_Obj
    // Antes do unmarshal: o valor zero é seguro de percorrer e um parse que
    // falha no meio deixa strings/arrays já alocados em `chunk`.
    defer {
        for &ch in chunk.choices {
            for &tc in ch.delta.tool_calls {
                if len(tc.id) > 0 do delete(tc.id)
                if len(tc.type) > 0 do delete(tc.type)
                if len(tc.function.name) > 0 do delete(tc.function.name)
                if len(tc.function.arguments) > 0 do delete(tc.function.arguments)
            }
            if len(ch.delta.tool_calls) > 0 do delete(ch.delta.tool_calls)
        }
        if len(chunk.choices) > 0 do delete(chunk.choices)
    }
    if unmarshal_err := json.unmarshal(transmute([]byte)payload, &chunk); unmarshal_err != nil {
        sse_json_error_destroy(unmarshal_err)
        return
    }

    for ch in chunk.choices {
        for tc in ch.delta.tool_calls {
            slot_idx := -1
            for existing, i in a.tool_calls {
                if existing.index == tc.index {
                    slot_idx = i
                    break
                }
            }
            if slot_idx < 0 {
                append(&a.tool_calls, SSE_Tool_Call {
                    index     = tc.index,
                    id        = strings.builder_make(),
                    type      = strings.builder_make(),
                    name      = strings.builder_make(),
                    arguments = strings.builder_make(),
                })
                slot_idx = len(a.tool_calls) - 1
            }
            slot := &a.tool_calls[slot_idx]
            if len(tc.id) > 0 do strings.write_string(&slot.id, tc.id)
            if len(tc.type) > 0 do strings.write_string(&slot.type, tc.type)
            if len(tc.function.name) > 0 do strings.write_string(&slot.name, tc.function.name)
            if len(tc.function.arguments) > 0 do strings.write_string(&slot.arguments, tc.function.arguments)
        }
    }
}

// O erro de campo do `encoding/json` carrega uma string alocada pelo parser
// (`field`); quem recebe o erro é o dono dela.
sse_json_error_destroy :: proc(err: json.Unmarshal_Error) {
    #partial switch e in err {
    case json.Unsupported_Type_Error:
        if raw_data(e.field) != nil do delete(e.field)
    case json.Unknown_Field_Error:
        if raw_data(e.field) != nil do delete(e.field)
    }
}
