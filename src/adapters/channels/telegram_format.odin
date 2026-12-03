package channels

import "core:strings"

// Conversão Markdown -> subconjunto HTML do Telegram.
//
// Fonte estrita: https://core.telegram.org/bots/api#html-style
// Tags permitidas aqui: <b>, <i>, <s>, <a>, <code>, <pre>, <blockquote>.
// Tudo que não for uma tag produzida por este arquivo é escapado; não há
// caminho para o modelo injetar HTML cru.
//
// O limite de 4096 do sendMessage é contado depois do parse das entidades,
// então a divisão continua sendo feita no Markdown de origem: o texto visível
// de cada pedaço fica abaixo do limite e nenhuma tag é cortada no meio.

@(private)
html_escape_char :: proc(b: ^strings.Builder, c: u8) {
    switch c {
    case '&': strings.write_string(b, "&amp;")
    case '<': strings.write_string(b, "&lt;")
    case '>': strings.write_string(b, "&gt;")
    case: strings.write_byte(b, c)
    }
}

@(private)
html_escape_into :: proc(b: ^strings.Builder, s: string) {
    for i in 0 ..< len(s) do html_escape_char(b, s[i])
}

@(private)
html_escape_attr_into :: proc(b: ^strings.Builder, s: string) {
    for i in 0 ..< len(s) {
        switch s[i] {
        case '"': strings.write_string(b, "&quot;")
        case '\'': strings.write_string(b, "&#39;")
        case: html_escape_char(b, s[i])
        }
    }
}

@(private)
find_unescaped :: proc(s: string, needle: string, start: int) -> int {
    if len(needle) == 0 do return -1
    i := start
    for i + len(needle) <= len(s) {
        if strings.has_prefix(s[i:], needle) {
            backslashes := 0
            j := i - 1
            for j >= 0 && s[j] == '\\' {
                backslashes += 1
                j -= 1
            }
            if backslashes % 2 == 0 do return i
        }
        i += 1
    }
    return -1
}

@(private)
backtick_run :: proc(s: string, start: int) -> int {
    n := 0
    for start + n < len(s) && s[start + n] == '`' do n += 1
    return n
}

@(private)
find_backtick_run :: proc(s: string, start, run_len: int, exact := false) -> int {
    i := start
    for i < len(s) {
        if s[i] == '`' {
            n := backtick_run(s, i)
            if (exact && n == run_len) || (!exact && n >= run_len) do return i
            i += n
        } else {
            i += 1
        }
    }
    return -1
}

@(private)
is_fence_close_line :: proc(s: string, pos, run_len: int) -> bool {
    n := backtick_run(s, pos)
    if n < run_len do return false
    j := pos + n
    for j < len(s) && (s[j] == ' ' || s[j] == '\t') do j += 1
    return j >= len(s) || s[j] == '\n' || s[j] == '\r'
}

@(private)
find_fence_close :: proc(s: string, start, run_len: int) -> int {
    i := start
    for i < len(s) {
        if s[i] == '`' && (i == 0 || s[i - 1] == '\n') {
            if is_fence_close_line(s, i, run_len) do return i
            i += backtick_run(s, i)
        } else {
            i += 1
        }
    }
    return -1
}

@(private)
is_word_byte :: proc(c: u8) -> bool {
    return c == '_' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

@(private)
safe_link :: proc(url: string) -> bool {
    return strings.has_prefix(url, "http://") ||
           strings.has_prefix(url, "https://") ||
           strings.has_prefix(url, "tg://")
}

@(private)
line_end :: proc(s: string, start: int) -> int {
    i := start
    for i < len(s) && s[i] != '\n' do i += 1
    return i
}

@(private)
is_table_separator_line :: proc(line: string) -> bool {
    s := strings.trim_space(line)
    if len(s) == 0 do return false
    has_dash := false
    for c in s {
        switch c {
        case '-': has_dash = true
        case '|', ':', ' ', '\t':
        case: return false
        }
    }
    return has_dash
}

@(private)
table_cells :: proc(line: string) -> []string {
    s := strings.trim_space(line)
    if len(s) > 0 && s[0] == '|' do s = s[1:]
    if len(s) > 0 && s[len(s) - 1] == '|' do s = s[:len(s) - 1]
    parts := strings.split(s, "|", context.temp_allocator)
    for i in 0 ..< len(parts) do parts[i] = strings.trim_space(parts[i])
    return parts
}

@(private)
markdown_has_table :: proc(md: string) -> bool {
    i := 0
    for i < len(md) {
        end := line_end(md, i)
        if end < len(md) && md[i] == '|' {
            sep_end := line_end(md, end + 1)
            if is_table_separator_line(md[end + 1:sep_end]) do return true
        }
        i = end + 1
    }
    return false
}

@(private)
write_table_row :: proc(b: ^strings.Builder, cells: []string, rich, header: bool, allocator := context.allocator) {
    if rich {
        strings.write_string(b, "<tr>")
        tag := header ? "th" : "td"
        for cell in cells {
            strings.write_string(b, "<")
            strings.write_string(b, tag)
            strings.write_string(b, ">")
            render_markdown(cell, b, allocator, false, true)
            strings.write_string(b, "</")
            strings.write_string(b, tag)
            strings.write_string(b, ">")
        }
        strings.write_string(b, "</tr>")
    } else {
        for cell, idx in cells {
            if idx > 0 do strings.write_string(b, " • ")
            render_markdown(cell, b, allocator, false, false)
        }
        strings.write_byte(b, '\n')
    }
}

@(private)
render_markdown :: proc(md: string, b: ^strings.Builder, allocator := context.allocator, blocks := true, rich := false) {
    i := 0
    line_start := true

    for i < len(md) {
        // Escapes Markdown: o caractere seguinte entra literal e escapado.
        if md[i] == '\\' && i + 1 < len(md) {
            switch md[i + 1] {
            case '\\', '`', '*', '_', '~', '[', ']', '(', ')', '#', '>', '|':
                html_escape_char(b, md[i + 1])
                i += 2
                line_start = false
                continue
            }
        }

        // Bloco de código: só no começo da linha e com três ou mais crases.
        if blocks && line_start && md[i] == '`' {
            run_len := backtick_run(md, i)
            if run_len >= 3 {
                nl := line_end(md, i)
                content_start := nl < len(md) ? nl + 1 : len(md)
                close := find_fence_close(md, content_start, run_len)
                if close >= 0 {
                    content_end := close
                    if content_end > content_start && md[content_end - 1] == '\n' {
                        content_end -= 1
                        if content_end > content_start && md[content_end - 1] == '\r' do content_end -= 1
                    }
                    strings.write_string(b, "<pre>")
                    html_escape_into(b, md[content_start:content_end])
                    strings.write_string(b, "</pre>")
                    i = close + backtick_run(md, close)
                    // A cerca de fechamento ocupa a linha inteira; preserva
                    // a quebra que separa o bloco do próximo parágrafo.
                    for i < len(md) && (md[i] == ' ' || md[i] == '\t') do i += 1
                    if i < len(md) && md[i] == '\r' do i += 1
                    if i < len(md) && md[i] == '\n' {
                        strings.write_byte(b, '\n')
                        i += 1
                    }
                    line_start = true
                    continue
                }
            }
        }

        // Tabela GFM. Em rich messages vira <table>; no HTML normal do
        // sendMessage não existe <table>, então as linhas viram texto com
        // separador visível em vez de deixar os pipes do Markdown.
        if blocks && line_start && md[i] == '|' {
            header_end := line_end(md, i)
            if header_end < len(md) {
                sep_start := header_end + 1
                sep_end := line_end(md, sep_start)
                if is_table_separator_line(md[sep_start:sep_end]) {
                    header := table_cells(md[i:header_end])
                    if rich do strings.write_string(b, "<table>")
                    write_table_row(b, header, rich, true, allocator)
                    row_start := sep_end + 1
                    for row_start < len(md) && md[row_start] == '|' {
                        row_end := line_end(md, row_start)
                        write_table_row(b, table_cells(md[row_start:row_end]), rich, false, allocator)
                        row_start = row_end + 1
                    }
                    if rich do strings.write_string(b, "</table>")
                    i = row_start
                    line_start = true
                    continue
                }
            }
        }

        // Títulos Markdown não existem no HTML normal do Telegram: viram
        // negrito. Rich messages aceitam h1..h6 de verdade.
        if blocks && line_start && md[i] == '#' {
            level := 0
            for i + level < len(md) && md[i + level] == '#' do level += 1
            if level >= 1 && level <= 6 && i + level < len(md) && md[i + level] == ' ' {
                start := i + level + 1
                end := line_end(md, start)
                if rich {
                    strings.write_string(b, "<h")
                    strings.write_byte(b, u8('0' + level))
                    strings.write_string(b, ">")
                } else {
                    strings.write_string(b, "<b>")
                }
                render_markdown(md[start:end], b, allocator, false, rich)
                if rich {
                    strings.write_string(b, "</h")
                    strings.write_byte(b, u8('0' + level))
                    strings.write_string(b, ">")
                } else {
                    strings.write_string(b, "</b>")
                }
                i = end
                line_start = true
                continue
            }
        }

        // Blockquote: consome linhas consecutivas que começam com `>`.
        if blocks && line_start && md[i] == '>' {
            strings.write_string(b, "<blockquote>")
            first := true
            for i < len(md) && md[i] == '>' {
                start := i + 1
                if start < len(md) && md[start] == ' ' do start += 1
                end := line_end(md, start)
                if !first do strings.write_byte(b, '\n')
                render_markdown(md[start:end], b, allocator, false, rich)
                first = false
                i = end
                if i < len(md) && md[i] == '\n' && i + 1 < len(md) && md[i + 1] == '>' {
                    i += 1
                } else {
                    break
                }
            }
            strings.write_string(b, "</blockquote>")
            line_start = true
            continue
        }

        // Código inline. Runs diferentes não fecham um ao outro.
        if md[i] == '`' {
            run_len := backtick_run(md, i)
            close := find_backtick_run(md, i + run_len, run_len, true)
            if close >= 0 {
                strings.write_string(b, "<code>")
                html_escape_into(b, md[i + run_len:close])
                strings.write_string(b, "</code>")
                i = close + run_len
                line_start = false
                continue
            }
        }

        // Negrito+itálico triplo, antes de `**`/`*`.
        if i + 2 < len(md) &&
           ((md[i] == '*' && md[i + 1] == '*' && md[i + 2] == '*') ||
            (md[i] == '_' && md[i + 1] == '_' && md[i + 2] == '_')) {
            marker := md[i:i + 3]
            close := find_unescaped(md, marker, i + 3)
            if close > i + 3 {
                strings.write_string(b, "<b><i>")
                render_markdown(md[i + 3:close], b, allocator, false, rich)
                strings.write_string(b, "</i></b>")
                i = close + 3
                line_start = false
                continue
            }
        }

        // Negrito/reserva de `__` antes de itálico `_`. `_` dentro de
        // identificadores (`snake_case`) não abre ênfase no CommonMark.
        if i + 1 < len(md) && ((md[i] == '*' && md[i + 1] == '*') ||
           (md[i] == '_' && md[i + 1] == '_' && (i == 0 || !is_word_byte(md[i - 1])))) {
            marker := md[i:i + 2]
            close := find_unescaped(md, marker, i + 2)
            if close > i + 2 && (md[i] != '_' || close + 2 == len(md) || !is_word_byte(md[close + 2])) {
                strings.write_string(b, "<b>")
                render_markdown(md[i + 2:close], b, allocator, false, rich)
                strings.write_string(b, "</b>")
                i = close + 2
                line_start = false
                continue
            }
        }

        if i + 1 < len(md) && md[i] == '~' && md[i + 1] == '~' {
            close := find_unescaped(md, "~~", i + 2)
            if close > i + 2 {
                strings.write_string(b, "<s>")
                render_markdown(md[i + 2:close], b, allocator, false, rich)
                strings.write_string(b, "</s>")
                i = close + 2
                line_start = false
                continue
            }
        }

        // Itálico simples. `**`/`__` já foram tratados acima. `_` dentro de
        // palavra não abre ênfase.
        if (md[i] == '*' || md[i] == '_') &&
           (md[i] != '_' || i == 0 || !is_word_byte(md[i - 1])) {
            close := find_unescaped(md, md[i:i + 1], i + 1)
            if close > i + 1 && (md[i] != '_' || close + 1 == len(md) || !is_word_byte(md[close + 1])) {
                strings.write_string(b, "<i>")
                render_markdown(md[i + 1:close], b, allocator, false, rich)
                strings.write_string(b, "</i>")
                i = close + 1
                line_start = false
                continue
            }
        }

        // Link inline. Sem URL segura, fica só o texto — nunca um href cru.
        if md[i] == '[' {
            close_bracket := -1
            for j := i + 1; j < len(md); j += 1 {
                if md[j] == ']' {
                    close_bracket = j
                    break
                }
            }
            if close_bracket >= 0 && close_bracket + 1 < len(md) && md[close_bracket + 1] == '(' {
                close_paren := -1
                depth := 1
                for j := close_bracket + 2; j < len(md); j += 1 {
                    switch md[j] {
                    case '(': depth += 1
                    case ')':
                        depth -= 1
                        if depth == 0 {
                            close_paren = j
                            break
                        }
                    }
                }
                if close_paren >= 0 {
                    text := md[i + 1:close_bracket]
                    url := md[close_bracket + 2:close_paren]
                    if safe_link(url) {
                        strings.write_string(b, "<a href=\"")
                        html_escape_attr_into(b, url)
                        strings.write_string(b, "\">")
                        html_escape_into(b, text)
                        strings.write_string(b, "</a>")
                    } else {
                        html_escape_into(b, text)
                    }
                    i = close_paren + 1
                    line_start = false
                    continue
                }
            }
        }

        if md[i] == '\n' {
            strings.write_byte(b, '\n')
            line_start = true
        } else {
            html_escape_char(b, md[i])
            line_start = false
        }
        i += 1
    }
}

// Converte Markdown em HTML do Telegram. O resultado é uma alocação do
// chamador; `delete` é obrigatório.
Markdown_To_Telegram_HTML :: proc(md: string, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    render_markdown(md, &b, allocator, true, false)
    return strings.to_string(b)
}

// Rich messages aceitam <table>, <h1>..<h6>, listas e outros blocos. Aqui só
// usamos a extensão necessária para tabelas; o resto continua igual.
Markdown_To_Telegram_Rich_HTML :: proc(md: string, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    render_markdown(md, &b, allocator, true, true)
    return strings.to_string(b)
}
