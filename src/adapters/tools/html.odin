package tools

import "core:strings"
import "core:fmt"
import "core:strconv"

// --- Utilidades de HTML (usadas pelas tools de web) ---

// Converte uma entidade HTML ("&amp;", "&#39;", "&nbsp;"...) para o texto real.
decode_entity :: proc(entity: string) -> (out: string, ok: bool) {
    switch entity {
    case "amp":   return "&", true
    case "lt":    return "<", true
    case "gt":    return ">", true
    case "quot":  return "\"", true
    case "apos":  return "'", true
    case "nbsp":  return " ", true
    case "ndash": return "-", true
    case "mdash": return "-", true
    case "hellip":return "...", true
    case "laquo": return "<<", true
    case "raquo": return ">>", true
    case "copy":  return "(c)", true
    case "reg":   return "(r)", true
    case "trade": return "(tm)", true
    case "euro":  return "EUR", true
    }

    if len(entity) > 1 && entity[0] == '#' {
        number := entity[1:]
        if len(number) == 0 do return "", false
        base := 10
        if number[0] == 'x' || number[0] == 'X' {
            number = number[1:]
            base = 16
        }
        value: int
        switch base {
        case 16: value, ok = strconv.parse_int(number, 16)
        case 10: value, ok = strconv.parse_int(number)
        }
        if ok && value > 0 && value <= 0x10FFFF {
            // Buffer do chamador: `tprintf` usa o alocador temporário e seria
            // invalidado antes de o texto ser copiado para o resultado.
            sb := strings.builder_make(context.allocator)
            strings.write_rune(&sb, rune(value))
            out = strings.clone(strings.to_string(sb))
            strings.builder_destroy(&sb)
            return out, true
        }
    }
    return "", false
}

// Remove tags, comentários, scripts e estilos, devolvendo texto legível.
// É intencionalmente tolerante: HTML da web raramente é bem formado.
html_to_text :: proc(html: string, allocator := context.allocator) -> string {
    sb := strings.builder_make(allocator)

    i := 0
    n := len(html)

    // Elementos cujo conteúdo não é texto útil.
    skip_tags := [?]string{"script", "style", "noscript", "svg", "head"}

    for i < n {
        c := html[i]

        // Comentário <!-- ... -->
        if c == '<' && strings.has_prefix(html[i:], "<!--") {
            end := strings.index(html[i:], "-->")
            if end < 0 do break
            i += end + 3
            continue
        }

        if c == '<' {
            // Encontra o fim da tag.
            end := strings.index_byte(html[i:], '>')
            if end < 0 do break
            tag := html[i + 1 : i + end]
            i += end + 1

            tag_name := tag
            for k in 0 ..< len(tag_name) {
                ch := tag_name[k]
                if ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' || ch == '/' {
                    tag_name = tag_name[:k]
                    break
                }
            }
            tag_lower := strings.to_lower(tag_name)

            // Pula o conteúdo de script/style/etc.
            skipped := false
            for skip in skip_tags {
                if tag_lower == skip {
                    skipped = true
                    break
                }
            }
            if skipped {
                close_at := find_closing_tag(html[i:], tag_lower)
                delete(tag_lower)
                if close_at < 0 {
                    // Sem fechamento: ignora o resto.
                    i = n
                } else {
                    i += close_at
                }
                continue
            }

            // Tags de bloco viram quebra de linha; o resto vira espaço.
            switch tag_lower {
            case "p", "div", "br", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6",
                 "section", "article", "header", "footer", "table", "blockquote", "pre":
                strings.write_byte(&sb, '\n')
            case "td", "th":
                strings.write_byte(&sb, ' ')
            }
            delete(tag_lower)
            continue
        }

        if c == '&' {
            // Entidade: procura ';' num intervalo curto.
            end := -1
            limit := min(i + 12, n)
            for k in i + 1 ..< limit {
                if html[k] == ';' {
                    end = k
                    break
                }
                if html[k] == ' ' || html[k] == '<' {
                    break
                }
            }
            if end > 0 {
                entity := html[i + 1 : end]
                if decoded, ok := decode_entity(entity); ok {
                    strings.write_string(&sb, decoded)
                    i = end + 1
                    continue
                }
            }
            strings.write_byte(&sb, c)
            i += 1
            continue
        }

        strings.write_byte(&sb, c)
        i += 1
    }

    // Copia o resultado e só então libera o buffer: `to_string` devolve uma
    // visão do buffer, não uma cópia independente.
    text := strings.to_string(sb)
    out := collapse_whitespace(text, allocator)
    strings.builder_destroy(&sb)
    return out
}

// Índice (relativo a `s`) do começo do conteúdo após </tag>.
find_closing_tag :: proc(s: string, tag_lower: string) -> int {
    sb := strings.builder_make(context.allocator)
    strings.write_string(&sb, "</")
    strings.write_string(&sb, tag_lower)
    closing := strings.clone(strings.to_string(sb))
    strings.builder_destroy(&sb)

    idx := strings.index(s, closing)
    delete(closing)
    if idx < 0 do return -1

    after := strings.index_byte(s[idx:], '>')
    if after < 0 do return -1
    return idx + after + 1
}

// Junta espaços repetidos, remove espaços nas pontas das linhas e linhas vazias extras.
// `text` é somente leitura: quem chama continua dono da memória.
collapse_whitespace :: proc(text: string, allocator := context.allocator) -> string {
    sb := strings.builder_make(allocator)

    pending_space := false
    pending_newline := false
    line_start := true

    for r in text {
        if r == '\n' {
            if !line_start {
                pending_newline = true
                pending_space = false
            }
            continue
        }
        if r == ' ' || r == '\t' || r == '\r' {
            if !line_start do pending_space = true
            continue
        }

        if pending_newline && !line_start {
            strings.write_byte(&sb, '\n')
        } else if pending_space && !line_start {
            strings.write_byte(&sb, ' ')
        }
        pending_space = false
        pending_newline = false

        strings.write_rune(&sb, r)
        line_start = false
    }

    // Copia antes de destruir o buffer do builder.
    out := strings.clone(strings.to_string(sb), allocator)
    strings.builder_destroy(&sb)
    return out
}

// Codifica um texto para uso em query string (percent-encoding).
url_encode :: proc(text: string, allocator := context.allocator) -> string {
    sb := strings.builder_make(allocator)
    defer strings.builder_destroy(&sb)

    for b in transmute([]byte)text {
        switch {
        case (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9'):
            strings.write_byte(&sb, b)
        case b == '-' || b == '_' || b == '.' || b == '~':
            strings.write_byte(&sb, b)
        case b == ' ':
            strings.write_byte(&sb, '+')
        case:
            fmt.sbprintf(&sb, "%%%02X", b)
        }
    }

    return strings.clone(strings.to_string(sb), allocator)
}

// Decodifica percent-encoding ("%3A%2F%2F" -> "://") e "+" como espaço.
url_decode :: proc(text: string, allocator := context.allocator) -> string {
    sb := strings.builder_make(allocator)
    defer strings.builder_destroy(&sb)

    i := 0
    for i < len(text) {
        c := text[i]
        if c == '%' && i + 2 < len(text) {
            hex := text[i + 1 : i + 3]
            if value, ok := strconv.parse_int(hex, 16); ok {
                strings.write_byte(&sb, u8(value))
                i += 3
                continue
            }
        }
        if c == '+' {
            strings.write_byte(&sb, ' ')
        } else {
            strings.write_byte(&sb, c)
        }
        i += 1
    }

    return strings.clone(strings.to_string(sb), allocator)
}
