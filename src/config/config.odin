package config

import "core:os"
import "core:strings"
import "core:fmt"
import "core:strconv"
import "../adapters/providers"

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
    fmt.println("Configurações em:", _config_path)

    // Status atual
    compat_base, compat_base_ok := get_env("OPENAI_COMPATIBLE_API_BASE")
    compat_key, compat_key_ok := get_env("OPENAI_COMPATIBLE_API_KEY")
    zai_key, zai_ok := get_env("ZAI_API_KEY")
    or_key, or_ok := get_env("OPENROUTER_API_KEY")
    tg_val, tg_ok := get_env("TELEGRAM_TOKEN")
    model_val, model_ok := get_env("DEFAULT_MODEL")
    
    // Sugestão inteligente de modelo
    if !model_ok {
        if compat_base_ok && strings.contains(compat_base, "openrouter.ai") do model_val = "openrouter/free"
        else if compat_base_ok && strings.contains(compat_base, "z.ai") do model_val = "glm-4.7"
        else do model_val = "custom-model"
    }

    fmt.println("\nStatus atual:")
    fmt.printf("- API Base:      %s\n", compat_base_ok ? compat_base : "[Vazio]")
    
    masked_key := "[Vazio]"
    if compat_key_ok {
        if len(compat_key) > 8 {
            masked_key = fmt.tprintf("%s****%s", compat_key[:4], compat_key[len(compat_key)-4:])
        } else {
            masked_key = "****"
        }
    }
    fmt.printf("- API Key:       %s\n", masked_key)
    fmt.printf("- Telegram Token: %s\n", tg_ok ? "[OK] (Canal Ativo)" : "[Vazio]")
    fmt.printf("- Modelo Padrão:  %s\n", model_val)

    fmt.print("\nDeseja alterar as configurações? (s/N): ")
    if strings.to_lower(read_line_stdin()) != "s" {
        fmt.println("Setup finalizado sem alterações.")
        return
    }

    fmt.println("\n[Seleção de Provedor]")
    fmt.println("0. Personalizado (Digitar URL manual)")
    for p, i in providers.known_providers {
        fmt.printf("%d. %s\n", i + 1, p.display)
    }
    
    fmt.print("Escolha uma opção (Enter para manter atual): ")
    choice_str := read_line_stdin()
    
    new_compat_base := compat_base
    selected_provider_name := ""
    if len(choice_str) > 0 {
        choice, ok := strconv.parse_int(choice_str)
        if ok && choice > 0 && choice <= len(providers.known_providers) {
            new_compat_base = providers.known_providers[choice - 1].url
            selected_provider_name = providers.known_providers[choice - 1].name
            fmt.printf("Selecionado: %s\n", providers.known_providers[choice - 1].display)
        } else if ok && choice == 0 {
            fmt.print("Digite a API_BASE manual (ex: https://api.openai.com/v1): ")
            new_compat_base = read_line_stdin()
        }
    }

    // Lógica inteligente para sugerir a melhor chave disponível
    suggested_key := compat_key
    has_suggestion := compat_key_ok

    if selected_provider_name == "openrouter" && or_ok {
        suggested_key = or_key
        has_suggestion = true
    } else if selected_provider_name == "zai" && zai_ok {
        suggested_key = zai_key
        has_suggestion = true
    }

    fmt.printf("Digite a API_KEY para este provedor [%s]: ", has_suggestion ? "Enter para MANTER ATUAL" : "OBRIGATÓRIO")
    new_compat_key := read_line_stdin()
    if len(new_compat_key) == 0 && has_suggestion do new_compat_key = suggested_key

    // --- Seleção de Modelo (com Discovery) ---
    fmt.printf("\nModelo Padrão (Enter = %s): ", model_val)
    new_model := ""
    
    if selected_provider_name == "openrouter" {
        fmt.println("\nBuscando modelos gratuitos do OpenRouter...")
        models := providers.fetch_openrouter_free_models()
        new_model = show_model_menu(models, "openrouter/free")
    } else if selected_provider_name == "groq" && len(new_compat_key) > 0 {
        fmt.println("\nBuscando modelos disponíveis no Groq...")
        models := providers.fetch_groq_models(new_compat_key)
        new_model = show_model_menu(models, "llama-3.3-70b-versatile")
    }

    if len(new_model) == 0 {
        input := read_line_stdin()
        if len(input) == 0 do new_model = model_val
        else do new_model = input
    }

    // --- Canal (Telegram) ---
    fmt.println("\n[Canais de Comunicação]")
    fmt.printf("TELEGRAM_TOKEN (Opcional) [%s]: ", tg_ok ? "MANTENDO" : "VAZIO")
    new_tg := read_line_stdin()
    if len(new_tg) == 0 && tg_ok do new_tg = tg_val

    // Monta o conteúdo do .env (Unificado)
    sb := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&sb)

    if len(new_compat_base) > 0 do fmt.sbprintf(&sb, "OPENAI_COMPATIBLE_API_BASE=\"%s\"\n", new_compat_base)
    if len(new_compat_key) > 0  do fmt.sbprintf(&sb, "OPENAI_COMPATIBLE_API_KEY=\"%s\"\n", new_compat_key)
    if len(new_tg) > 0          do fmt.sbprintf(&sb, "TELEGRAM_TOKEN=\"%s\"\n", new_tg)
    fmt.sbprintf(&sb, "DEFAULT_MODEL=\"%s\"\n", new_model)
    
    // Preserva as chaves antigas apenas se o usuário as tiver, mas o Agnt usará a OPENAI_COMPATIBLE_*
    if zai_ok do fmt.sbprintf(&sb, "ZAI_API_KEY=\"%s\"\n", zai_key)
    if or_ok  do fmt.sbprintf(&sb, "OPENROUTER_API_KEY=\"%s\"\n", or_key)

    // Salva o arquivo
    env_path := strings.concatenate({_config_path, "/.env"}, context.allocator)
    defer delete(env_path)
    
    err := os.write_entire_file(env_path, transmute([]byte)strings.to_string(sb))
    if err == 0 {
        fmt.println("\n✅ Configuração salva com sucesso!")
        load_env_file(env_path)
    } else {
        fmt.printf("\n❌ Erro ao salvar: %d\n", err)
    }
}

// Auxiliar para ler linha do stdin de forma limpa
read_line_stdin :: proc() -> string {
    buf: [512]byte
    n, _ := os.read(os.stdin, buf[:])
    return strings.clone(strings.trim_space(string(buf[:n])))
}

// Auxiliar para mostrar menu de modelos e retornar o ID selecionado
show_model_menu :: proc(models: [dynamic]providers.Provider_Model_Info, default_id: string) -> string {
    defer {
        for m in models {
            delete(m.id)
            delete(m.name)
        }
        delete(models)
    }

    if len(models) == 0 do return ""

    fmt.println("Modelos encontrados:")
    fmt.printf("0. Manter padrão (%s)\n", default_id)
    fmt.println("m. Manual (Digitar nome de modelo específico)")
    for m, i in models {
        fmt.printf("%d. %s\n", i + 1, m.name)
    }
    
    fmt.print("Escolha um modelo: ")
    choice_str := read_line_stdin()
    if len(choice_str) == 0 do return ""

    if choice_str == "m" {
        fmt.print("Digite o ID do modelo: ")
        return read_line_stdin()
    }

    choice, ok := strconv.parse_int(choice_str)
    if ok && choice > 0 && choice <= len(models) {
        id := strings.clone(models[choice - 1].id)
        fmt.printf("Selecionado: %s\n", id)
        return id
    } else if ok && choice == 0 {
        return strings.clone(default_id)
    }

    return ""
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
