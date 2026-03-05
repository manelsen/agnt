package config

import "core:os"
import "core:strings"
import "core:fmt"

_env_map: map[string]string
_workspace_path: string
_config_path:    string

init :: proc() {
    _env_map = make(map[string]string)

    home, ok := os.lookup_env("HOME", context.allocator)
    if !ok {
        home = "."
    }
    _workspace_path = strings.concatenate({home, "/.agnt/workspace"}, context.allocator)
    _config_path    = strings.concatenate({home, "/.agnt/config"}, context.allocator)
    
    // Garante diretórios
    parent := strings.concatenate({home, "/.agnt"}, context.allocator)
    os.make_directory(parent)
    os.make_directory(_workspace_path)
    os.make_directory(_config_path)
    
    // Tenta carregar .env do diretório de config
    env_in_config := strings.concatenate({_config_path, "/.env"}, context.allocator)
    defer delete(env_in_config)
    load_env_file(env_in_config)
    
    // Fallback/Override: Tenta carregar .env do diretório atual (projeto)
    load_env_file(".env")
    
    fmt.printf("[Config] Config: %s | Workspace: %s\n", _config_path, _workspace_path)
}

get_workspace_path :: proc() -> string {
    return _workspace_path
}

get_config_path :: proc() -> string {
    return _config_path
}

interactive_setup :: proc() {
    fmt.println("\n--- 🔨 Agnt Setup Interativo ---")
    fmt.println("Vamos configurar seu ambiente global em:", _config_path)

    env_path := strings.concatenate({_config_path, "/.env"}, context.allocator)
    defer delete(env_path)

    // Se já existe, pergunta se quer sobrescrever
    if os.exists(env_path) {
        fmt.print("O arquivo .env já existe. Sobrescrever? (s/N): ")
        buf: [16]byte
        n, _ := os.read(os.stdin, buf[:])
        res := strings.trim_space(string(buf[:n]))
        if strings.to_lower(res) != "s" {
            fmt.println("Setup cancelado.")
            return
        }
    }

    // Coleta de chaves
    fmt.print("Digite sua ZAI_API_KEY: ")
    zai_key := read_line_stdin()
    
    fmt.print("Digite seu TELEGRAM_TOKEN (opcional, deixe vazio para CLI): ")
    tg_token := read_line_stdin()

    // Monta o conteúdo do .env
    sb := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&sb)

    fmt.sbprintf(&sb, "ZAI_API_KEY=\"%s\"\n", zai_key)
    if len(tg_token) > 0 {
        fmt.sbprintf(&sb, "TELEGRAM_TOKEN=\"%s\"\n", tg_token)
    }

    // Salva o arquivo
    err := os.write_entire_file(env_path, transmute([]byte)strings.to_string(sb))
    if err == 0 {
        fmt.println("\n✅ Configuração salva com sucesso em:", env_path)
        // Recarrega as chaves na memória
        load_env_file(env_path)
    } else {
        fmt.printf("\n❌ Erro ao salvar configuração: %d\n", err)
    }
}

// Auxiliar para ler linha do stdin de forma limpa
read_line_stdin :: proc() -> string {
    buf: [512]byte
    n, _ := os.read(os.stdin, buf[:])
    return strings.clone(strings.trim_space(string(buf[:n])))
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
