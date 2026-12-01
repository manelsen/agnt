package agnt_util

import "core:fmt"
import "core:strings"

// Escapa uma string para virar conteúdo de JSON.
//
// Antes havia **três** cópias disto — aqui duas (`channels/telegram.odin` e
// `providers/compatible.odin`), ambas idênticas, mais uma quarta em
// `agnt_core/session_store.odin` com outro nome e uma diferença: aquela recebe
// bytes e esta recebe runas.
//
// Código copiado não fica igual: as duas primeiras já tinham divergido nos
// comentários, e a divergência seguinte seria num caso de escape (barra
// invertida, caractere de controle) — onde o resultado não é "feio", é JSON
// inválido e requisição recusada.
//
// Regras aplicadas:
//  * `"` e `\` escapados;
//  * os atalhos que a RFC 8259 permite (`\b \f \n \r \t`);
//  * qualquer caractere de controle (< 0x20) e DEL (0x7F) como `\uXXXX` — JSON
//    não aceita controle cru no meio da string.
json_escape :: proc(s: string, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    for r in s {
        switch r {
        case '"':  strings.write_string(&b, `\"`)
        case '\\': strings.write_string(&b, `\\`)
        case '\b': strings.write_string(&b, `\b`)
        case '\f': strings.write_string(&b, `\f`)
        case '\n': strings.write_string(&b, `\n`)
        case '\r': strings.write_string(&b, `\r`)
        case '\t': strings.write_string(&b, `\t`)
        case:
            if r < 0x20 || r == 0x7F {
                fmt.sbprintf(&b, "\\u%04x", u32(r))
            } else {
                strings.write_rune(&b, r)
            }
        }
    }
    return strings.to_string(b)
}
