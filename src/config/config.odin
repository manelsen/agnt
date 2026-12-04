package config

import "core:os"
import "core:strings"
import "core:fmt"
import "core:strconv"
import "../adapters/providers"
import "../agnt_util"

_env_map: map[string]string
_workspace_path: string
_config_path:    string
_state_root:     string

// Monta o caminho base do estado.
//
// Antes: `HOME` ausente virava `"."`, e o caminho relativo `./.agnt` resolvia
// para o cwd — em container isso dava `/.agnt` quando o cwd era `/`, criando
// diretório na raiz ou falhando de forma confusa.
//
// Regra (RFC 002 §2.3): `AGNT_HOME` manda; senão `$HOME/.agnt`; sem nenhum dos
// dois, `ok=false` e quem chamou decide morrer com mensagem.
resolve_state_root :: proc() -> (root: string, ok: bool) {
    return agnt_util.resolve_state_root(context.allocator)
}

get_state_root :: proc() -> string {
    return _state_root
}

init :: proc() {
    _env_map = make(map[string]string)

    root, root_ok := resolve_state_root()
    if !root_ok {
        // Este é o caminho de recusa: `main.odin` chama `config.init()` cedo,
        // então morrer aqui é a mensagem que o usuário vê.
        fmt.println("[Erro] Não sei onde guardar o estado: `HOME` não está definido.")
        fmt.println("       Rode com HOME definido ou aponte AGNT_HOME para um diretório seu:")
        fmt.println("         AGNT_HOME=/var/lib/agnt ./agnt")
        os.exit(1)
    }
    _state_root = root
    _workspace_path = strings.concatenate({root, "/workspace"}, context.allocator)
    _config_path    = strings.concatenate({root, "/config"}, context.allocator)

    // Garante diretórios. Erro explícito, não silencioso: um AGNT_HOME em
    // caminho inválido tem que doer agora, não no primeiro `remember`.
    if err := os.make_directory_all(root); err != nil && err != .Exist {
        fmt.printf("[Erro] Não consegui criar %s: %v\n", root, err)
        os.exit(1)
    }
    os.make_directory(_workspace_path)
    os.make_directory(_config_path)
    
    // Tenta carregar .env do diretório de config
    env_in_config := strings.concatenate({_config_path, "/.env"}, context.allocator)
    defer delete(env_in_config)
    // O gate considera o cifrado também: depois da migração o `.env` não existe
    // mais, e sem isto o `.env.enc` ficaria órfão no disco — configurado e
    // ignorado, que é a pior combinação para diagnosticar.
    if os.exists(env_in_config) || os.exists(env_vault_path(env_in_config, context.temp_allocator)) {
        fmt.printf("[Config] Carregando config global: %s\n", env_in_config)
        load_env_file_secrets(env_in_config)
    }
    
    // Fallback/Override: Tenta carregar .env do diretório atual (projeto)
    if os.exists(".env") {
        fmt.println("[Config] AVISO: Sobrescrevendo com .env local do projeto.")
        load_env_file(".env")
    }
    
    fmt.printf("[Config] Estado: %s | Config: %s | Workspace: %s\n", _state_root, _config_path, _workspace_path)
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
    answer, got_answer := agnt_util.read_line_trimmed()
    // Comparação sem alocar: `to_lower` tinha um buffer que precisava de um
    // dono; `equal_fold` resolve sem criar string intermediária.
    if !got_answer || !strings.equal_fold(answer, "s") {
        fmt.println("Setup finalizado sem alterações.")
        return
    }

    // Variáveis de estado do setup
    step := 0
    new_compat_base := compat_base
    new_compat_key := compat_key
    new_model := model_val
    new_tg := tg_val
    selected_provider_name := ""
    recommended_model := model_val

    for step < 5 {
        switch step {
        case 0: // Seleção de Provedor
            fmt.println("\n[Passo 1: Provedor]")
            fmt.println("0. Personalizado (Digitar URL manual)")
            for p, i in providers.known_providers {
                fmt.printf("%d. %s\n", i + 1, p.display)
            }
            fmt.print("Escolha uma opção (Enter para manter, 'q' para sair): ")
            choice_str := read_line_stdin()
            
            if choice_str == "q" do return
            if len(choice_str) == 0 {
                step += 1
                continue
            }

            choice, ok := strconv.parse_int(choice_str)
            if ok && choice > 0 && choice <= len(providers.known_providers) {
                new_compat_base = providers.known_providers[choice - 1].url
                selected_provider_name = providers.known_providers[choice - 1].name
                recommended_model = providers.known_providers[choice - 1].default_model
                fmt.printf("Selecionado: %s\n", providers.known_providers[choice - 1].display)
                step += 1
            } else if ok && choice == 0 {
                fmt.print("Digite a API_BASE manual (ex: https://api.openai.com/v1): ")
                new_compat_base = read_line_stdin()
                selected_provider_name = "custom"
                step += 1
            }

        case 1: // API Key
            fmt.println("\n[Passo 2: API Key]")
            suggested_key := new_compat_key
            has_suggestion := len(new_compat_key) > 0

            if selected_provider_name == "openrouter" && or_ok {
                suggested_key = or_key
                has_suggestion = true
            } else if selected_provider_name == "zai" && zai_ok {
                suggested_key = zai_key
                has_suggestion = true
            }

            fmt.printf("Digite a API_KEY para este provedor [%s]: ", has_suggestion ? "Enter para manter, 'b' para voltar" : "OBRIGATÓRIO, 'b' para voltar")
            input := read_line_stdin()
            
            if input == "b" {
                step -= 1
            } else {
                if len(input) > 0 {
                    new_compat_key = input
                } else if !has_suggestion {
                    fmt.println("API Key é obrigatória para este provedor.")
                    continue
                }
                step += 1
            }

        case 2: // Seleção de Modelo
            fmt.println("\n[Passo 3: Modelo]")
            fmt.printf("Buscando modelos disponíveis em %s...\n", new_compat_base)
            
            models: [dynamic]providers.Provider_Model_Info
            if selected_provider_name == "openrouter" {
                models = providers.fetch_openrouter_free_models()
            } else if len(new_compat_base) > 0 && len(new_compat_key) > 0 {
                models = providers.fetch_generic_models(new_compat_base, new_compat_key)
            }

            model_choice := show_model_menu(models, recommended_model)
            if model_choice == "back" {
                step -= 1
            } else if len(model_choice) > 0 {
                new_model = model_choice
                step += 1
            } else {
                // Se falhou o discovery ou deu enter vazio no manual
                fmt.printf("Digite o ID do modelo manualmente (Enter = %s, 'b' para voltar): ", new_model)
                input := read_line_stdin()
                if input == "b" {
                    step -= 1
                } else {
                    if len(input) > 0 do new_model = input
                    step += 1
                }
            }

        case 3: // Telegram
            fmt.println("\n[Passo 4: Comunicação]")
            fmt.printf("TELEGRAM_TOKEN (Opcional) [%s]: ", len(new_tg) > 0 ? "MANTENDO, 'b' para voltar" : "VAZIO, 'b' para voltar")
            input := read_line_stdin()
            if input == "b" {
                step -= 1
            } else {
                if len(input) > 0 do new_tg = input
                step += 1
            }

        case 4: // Confirmação Final
            fmt.println("\n--- Resumo das Alterações ---")
            fmt.printf("Provedor: %s\n", new_compat_base)
            fmt.printf("Modelo:   %s\n", new_model)
            fmt.printf("Telegram: %s\n", len(new_tg) > 0 ? "[Configurado]" : "[Vazio]")
            fmt.print("\nSalvar estas configurações? (s/N/b para voltar): ")
            confirm_input := read_line_stdin()
            defer delete(confirm_input)
            if strings.equal_fold(confirm_input, "s") {
                step += 1 // Vai para o salvamento
            } else if strings.equal_fold(confirm_input, "b") {
                step -= 1
            } else {
                fmt.println("Setup cancelado.")
                return
            }
        }
    }

    // Salva o arquivo (Unificado)
    sb := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&sb)

    if len(new_compat_base) > 0 do fmt.sbprintf(&sb, "OPENAI_COMPATIBLE_API_BASE=\"%s\"\n", new_compat_base)
    if len(new_compat_key) > 0  do fmt.sbprintf(&sb, "OPENAI_COMPATIBLE_API_KEY=\"%s\"\n", new_compat_key)
    if len(new_tg) > 0          do fmt.sbprintf(&sb, "TELEGRAM_TOKEN=\"%s\"\n", new_tg)
    fmt.sbprintf(&sb, "DEFAULT_MODEL=\"%s\"\n", new_model)
    
    if zai_ok do fmt.sbprintf(&sb, "ZAI_API_KEY=\"%s\"\n", zai_key)
    if or_ok  do fmt.sbprintf(&sb, "OPENROUTER_API_KEY=\"%s\"\n", or_key)

    env_path := strings.concatenate({_config_path, "/.env"}, context.allocator)
    defer delete(env_path)
    
    err := os.write_entire_file(env_path, transmute([]byte)strings.to_string(sb))
    if err == nil {
        // O arquivo contém API keys: 0644 deixaria qualquer usuário da máquina
        // ler. `write_entire_file` cria com o umask do processo (022).
        os.chmod(env_path, os.Permissions{.Read_User, .Write_User})
        fmt.println("\n✅ Configuração salva com sucesso!")
        load_env_file(env_path)
    } else {
        fmt.printf("\n❌ Erro ao salvar: %v\n", err)
    }
}

// Auxiliar para ler linha do stdin de forma limpa
read_line_stdin :: proc() -> string {
    line, ok := agnt_util.read_line_trimmed()
    if !ok do return ""
    return strings.clone(line)
}

// Auxiliar para mostrar menu de modelos e retornar o ID selecionado (com paginação)
show_model_menu :: proc(models: [dynamic]providers.Provider_Model_Info, default_id: string) -> string {
    defer {
        for m in models {
            delete(m.id)
            delete(m.name)
        }
        delete(models)
    }

    if len(models) == 0 do return ""

    page_size := 10
    current_page := 0
    total_pages := (len(models) + page_size - 1) / page_size

    for {
        fmt.printf("\n--- Modelos encontrados (Página %d/%d) ---\n", current_page + 1, total_pages)
        fmt.printf("0. Manter padrão (%s)\n", default_id)
        fmt.println("m. Manual (Digitar nome de modelo específico)")
        
        start := current_page * page_size
        end := min(start + page_size, len(models))

        for i := start; i < end; i += 1 {
            fmt.printf("%d. %s\n", i + 1, models[i].name)
        }

        if total_pages > 1 {
            if current_page < total_pages - 1 do fmt.print("n. Próxima página | ")
            if current_page > 0               do fmt.print("p. Página anterior | ")
        }
        fmt.print("\nEscolha um modelo ou comando ('b' para voltar): ")
        
        choice_str := read_line_stdin()
        if len(choice_str) == 0 do return ""

        if choice_str == "b" {
            return "back"
        } else if choice_str == "m" {
            fmt.print("Digite o ID do modelo: ")
            return read_line_stdin()
        } else if choice_str == "n" && current_page < total_pages - 1 {
            current_page += 1
            continue
        } else if choice_str == "p" && current_page > 0 {
            current_page -= 1
            continue
        }

        choice, ok := strconv.parse_int(choice_str)
        if ok && choice > 0 && choice <= len(models) {
            id := strings.clone(models[choice - 1].id)
            fmt.printf("Selecionado: %s\n", id)
            return id
        } else if ok && choice == 0 {
            return strings.clone(default_id)
        }
        
        fmt.println("Opção inválida.")
    }
}

load_env_file :: proc(filename: string) {
    // Em Odin, a versão atual de os.read_entire_file exige um alocador e retorna (data, err)
    data, err := os.read_entire_file(filename, context.allocator)
    if err != nil { // Em Odin, nil significa sucesso (sem erro)
        return
    }
    defer delete(data)

    contents := string(data)
    lines := strings.split_lines(contents)
    defer delete(lines)

    // `.env` em claro é cifrado e renomeado (ver `load_env_file_secrets`).
    // Aqui só se lê o que já está aberto — o formato cifrado nem chega neste
    // laço, porque o arquivo tem outro nome.
    for line in lines {
        trimmed := strings.trim_space(line)
        if len(trimmed) == 0 || trimmed[0] == '#' {
            continue
        }

        pair := strings.split_n(trimmed, "=", 2)
        if len(pair) != 2 {
            // Antes isto era silencioso: um .env com linha sem "=" virava
            // configuração vazia e o erro só aparecia longe da causa.
            fmt.printf("[Config] Aviso: linha inválida em %s (sem '='): %s\n", filename, trimmed)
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

// --- Cofre: `.env` com segredos ---
//
// Por que `.env.enc` e não cifrar o `.env` no lugar: o painel do provedor, o
// `docker --env-file` e o `systemd EnvironmentFile=` conhecem `.env`. Trocar o
// formato do arquivo que o usuário conhece quebra tudo isso — e ele passa a não
// conseguir inspecionar a própria configuração.
//
// Então: o `.env` que estiver em claro é cifrado e MOVIDO para `.env.enc`, com
// aviso. A partir daí só `.env.enc` existe, e só o agente o abre.
ENV_VAULT_FILE :: ".enc"

is_secret_key :: proc(key: string) -> bool {
    upper := strings.to_upper(key)
    defer delete(upper)
    // Nomes que guardam credencial de fato. `DEFAULT_MODEL`, `AGNT_HOME`,
    // `AGNT_HOOK_PORT` e afins ficam em claro de propósito: não são segredo, e
    // esconder configuração sem motivo só atrapalha diagnóstico.
    if strings.contains(upper, "API_KEY") do return true
    if strings.contains(upper, "TOKEN") do return true
    if strings.contains(upper, "SECRET") do return true
    if strings.contains(upper, "PASSWORD") do return true
    if strings.has_suffix(upper, "_KEY") do return true
    if strings.has_suffix(upper, "APIKEY") do return true
    return false
}

// Separa um texto `.env` em (não-segredos, segredos), preservando as linhas.
// Função pura — é o que os testes exercitam sem tocar em disco.
split_env_by_secret :: proc(text: string) -> (publico: string, segredo: string) {
    pub := strings.builder_make()
    sec := strings.builder_make()

    lines := strings.split_lines(text)
    defer delete(lines)
    for line in lines {
        trimmed := strings.trim_space(line)
        dest := &pub
        if len(trimmed) > 0 && trimmed[0] != '#' {
            if eq := strings.index_byte(trimmed, '='); eq > 0 {
                key := strings.trim_space(trimmed[:eq])
                if is_secret_key(key) do dest = &sec
            }
        }
        strings.write_string(dest, line)
        strings.write_string(dest, "\n")
    }

    publico = strings.to_string(pub)
    segredo = strings.to_string(sec)
    return
}

// Chave do cofre para a configuração. Mesmo diretório (`vault.key`), então o
// `vault.key` de um agente abre o `.env.enc` dele e nada mais.
config_vault_key :: proc() -> (key: []byte, ok: bool) {
    if _cfg_vault_tried do return _cfg_vault_key, len(_cfg_vault_key) > 0
    _cfg_vault_tried = true

    k, created, err := agnt_util.vault_load_or_create_key(_config_path)
    if len(err) > 0 {
        fmt.printf("[Cofre] %s\n", err)
        return nil, false
    }
    if created {
        fmt.println("[Cofre] chave criada em vault.key (0600).")
    }
    _cfg_vault_key = k
    return _cfg_vault_key, true
}

_cfg_vault_key: []byte
_cfg_vault_tried: bool

// Caminho do `.env` cifrado, ao lado do `.env`.
env_vault_path :: proc(env_path: string, allocator := context.allocator) -> string {
    return strings.concatenate({env_path, ENV_VAULT_FILE}, allocator)
}

// Carrega a configuração do agente: `.env` (público, em claro) + `.env.enc`
// (segredos, cifrados).
//
// Por que DOIS arquivos e não um cifrado por inteiro: a primeira versão cifrava
// tudo e removia o `.env`. Resultado medido no binário: o `.env.enc` ficou com
// 89 bytes (só os segredos) e a configuração pública — base do provedor, modelo,
// porta do hook — desapareceu. O agente subia sem provedor configurado.
//
// A separação tem a vantagem de deixar visível o que não é segredo: modelo,
// `AGNT_HOME`, porta. Esconder isso só atrapalharia diagnóstico, e o usuário
// continua podendo inspecionar a própria configuração.
//
// Migração: `.env` em claro → segredos vão para `.env.enc` e o `.env` é
// REESCRITO só com as linhas públicas (0600). Nunca removido.
load_env_file_secrets :: proc(env_path: string) {
    enc_path := env_vault_path(env_path, context.temp_allocator)

    key, has_key := config_vault_key()
    if !has_key {
        if os.exists(env_path) {
            fmt.println("[Cofre] AVISO: chave indisponível; segredos seguem EM CLARO no .env.")
            load_env_file(env_path)
        }
        return
    }

    // 1) Segredos cifrados: caso normal a partir da migração.
    if os.exists(enc_path) {
        plain, err := agnt_util.vault_read_file(key, enc_path, context.allocator)
        if len(err) > 0 {
            // Não cai para o `.env` em claro: se o cifrado existe e não abre,
            // ler o em claro esconderia o problema (chave trocada).
            fmt.printf("[Cofre] %s\n", err)
            return
        }
        defer delete(plain)
        _env_map_from_text(string(plain), enc_path)
    }

    if !os.exists(env_path) do return

    if os.exists(enc_path) {
        // Já migrado: o `.env` só tem o que é público.
        load_env_file(env_path)
        return
    }

    // 2) Só `.env` em claro: migra os segredos para o lado.
    data, read_err := os.read_entire_file(env_path, context.allocator)
    if read_err != nil do return
    defer delete(data)

    publico, segredo := split_env_by_secret(string(data))
    defer delete(publico)
    defer delete(segredo)

    if len(segredo) == 0 {
        // Nada a cifrar: não cria `.env.enc` vazio, que só confundiria.
        load_env_file(env_path)
        return
    }

    if vault_err := agnt_util.vault_write_file(key, enc_path, transmute([]byte)segredo); len(vault_err) > 0 {
        fmt.printf("[Cofre] não consegui cifrar os segredos de %s: %s\n", env_path, vault_err)
        load_env_file(env_path)
        return
    }
    _env_map_from_text(segredo, enc_path)

    // Reescreve o `.env` só com as linhas públicas. Só DEPOIS de o cifrado estar
    // no disco: se a escrita falhar aqui, o `.env` antigo continua completo e
    // nada foi perdido.
    if write_err := os.write_entire_file(env_path, transmute([]byte)publico); write_err != nil {
        fmt.printf("[Cofre] cifrei os segredos, mas não consegui limpar o .env: %v\n", write_err)
    } else {
        os.chmod(env_path, os.Permissions{.Read_User, .Write_User})
        fmt.printf("[Cofre] segredos de %s cifrados em .env.enc; o .env ficou só com o que é público.\n", env_path)
    }
    load_env_file(env_path)
}

// Preenche `_env_map` a partir de um texto `.env`, sem tocar em disco.
// Extraído de `load_env_file` para o cofre poder usar o conteúdo decifrado.
_env_map_from_text :: proc(contents: string, filename: string) {
    lines := strings.split_lines(contents)
    defer delete(lines)

    for line in lines {
        trimmed := strings.trim_space(line)
        if len(trimmed) == 0 || trimmed[0] == '#' do continue

        pair := strings.split_n(trimmed, "=", 2)
        if len(pair) != 2 do continue

        key := strings.trim_space(pair[0])
        val_str := strings.trim_space(pair[1])
        if len(val_str) >= 2 {
            if (val_str[0] == '"' && val_str[len(val_str)-1] == '"') ||
               (val_str[0] == '\'' && val_str[len(val_str)-1] == '\'') {
                val_str = val_str[1:len(val_str)-1]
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

// Igual a `get_env`, mas sempre devolve uma cópia que o chamador pode liberar.
// Use quando o valor for guardado além do escopo ou quando a origem (mapa ou
// ambiente do processo) não importa. `get_env` devolve string emprestada do
// mapa ou alocada pelo SO, sem como o chamador saber qual.
get_env_clone :: proc(key: string, allocator := context.allocator) -> (string, bool) {
    if val, ok := _env_map[key]; ok {
        return strings.clone(val, allocator), true
    }
    return os.lookup_env(key, allocator)
}
