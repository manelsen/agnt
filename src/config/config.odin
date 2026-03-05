package config

import "core:os"
import "core:strings"
import "core:fmt"

_env_map: map[string]string

init :: proc() {
    _env_map = make(map[string]string)
    load_env_file(".env")
}

load_env_file :: proc(filename: string) {
    // Em Odin, a versão atual de os.read_entire_file exige um alocador e retorna (data, err)
    data, err := os.read_entire_file(filename, context.allocator)
    if err != 0 { // Em Odin, 0 (os.ERROR_NONE) significa sucesso
        return
    }
    defer delete(data)

    contents := string(data)
    lines := strings.split_lines(contents)
    defer delete(lines)

    for line in lines {
        trimmed := strings.trim_space(line)
        if len(trimmed) == 0 || trimmed[0] == '#' {
            continue
        }

        pair := strings.split_n(trimmed, "=", 2)
        if len(pair) != 2 {
            continue
        }

        key := strings.trim_space(pair[0])
        val_str := strings.trim_space(pair[1])

        // Remove quotes if present
        if len(val_str) >= 2 {
            if (val_str[0] == '"' && val_str[len(val_str)-1] == '"') || 
               (val_str[0] == '\'' && val_str[len(val_str)-1] == '\'') {
                val_str = val_str[1 : len(val_str)-1]
            }
        }

        _env_map[strings.clone(key)] = strings.clone(val_str)
    }
}

get_env :: proc(key: string) -> (string, bool) {
    // 1. Check .env map
    if val, ok := _env_map[key]; ok {
        return val, true
    }

    // 2. Fallback to OS env
    return os.lookup_env(key, context.allocator)
}
