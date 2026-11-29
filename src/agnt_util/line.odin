package agnt_util

import "core:os"
import "core:strings"

// Leitor de linhas com buffer.
//
// `os.read` devolve tudo o que estiver disponível no pipe, não uma linha.
// Sem buffer próprio, entradas por pipe (ou várias linhas coladas de uma vez)
// eram consumidas inteiras no primeiro read, quebrando menus interativos.
_line_buf: [8192]byte
_line_len: int
_line_pos: int

// Retorna a próxima linha (sem o '\n' e sem '\r'), ou ok=false no fim do stdin.
read_line :: proc() -> (line: string, ok: bool) {
    for {
        for i in _line_pos ..< _line_len {
            if _line_buf[i] == '\n' {
                line = string(_line_buf[_line_pos:i])
                _line_pos = i + 1
                line = strings.trim_suffix(line, "\r")
                return line, true
            }
        }

        // Nada pendente no buffer: descarta o que já foi consumido.
        if _line_pos > 0 {
            remaining := _line_len - _line_pos
            if remaining > 0 {
                copy(_line_buf[:remaining], _line_buf[_line_pos:_line_len])
            }
            _line_len = remaining
            _line_pos = 0
        }

        // Sem espaço para mais dados: devolve o que tem como última linha.
        if _line_len >= len(_line_buf) {
            line = strings.trim_suffix(string(_line_buf[:_line_len]), "\r")
            _line_len = 0
            return line, true
        }

        n, err := os.read(os.stdin, _line_buf[_line_len:])
        if err != nil || n <= 0 {
            // EOF: entrega o resto sem newline final, se houver.
            if _line_len > 0 {
                line = strings.trim_suffix(string(_line_buf[:_line_len]), "\r")
                _line_len = 0
                _line_pos = 0
                return line, true
            }
            return "", false
        }
        _line_len += n
    }
}

// Como `read_line`, mas remove espaços das pontas e devolve false em EOF.
read_line_trimmed :: proc() -> (line: string, ok: bool) {
    line, ok = read_line()
    if ok do line = strings.trim_space(line)
    return
}
