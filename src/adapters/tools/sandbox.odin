package tools

import "core:fmt"
import "core:os"
import "core:strings"

// Sandbox do `run_shell_command` via bubblewrap.
//
// Antes: o comando rodava com o UID do agente, com rede e com leitura de toda a
// $HOME. As proteções de workspace (read_file/write_file) valiam até a fronteira
// do shell, e a partir dali não valia nada.
//
// As três decisões (docs/bubblewrap-decisoes.md) estão implementadas como:
//
//  1. rede CORTADA por padrão (`--unshare-all` sem `--share-net`); quem precisa
//     pede `network: true` no tool.
//  2. `/workspace` rw e o diretório de estado SOMENTE LEITURA — montá-lo rw
//     daria a uma tool de shell o poder de reescrever a própria configuração.
//  3. falha FECHADA com escape explícito: `auto` recusa o comando quando não há
//     `bwrap`; `off` roda com aviso no boot.
//
// Ver docs/RFC-003-sandbox-do-shell.md e docs/PRD-003-sandbox-do-shell.md.

Sandbox_Mode :: enum {
    Auto,     // bwrap presente → usa; ausente → recusa o comando
    Off,      // sem sandbox, com aviso na inicialização
    Required, // exige bwrap; ausente → recusa
}

Sandbox_Plan :: struct {
    mode:      Sandbox_Mode,
    bwrap:     string, // caminho resolvido; "" quando ausente
    available: bool,
    reason:    string, // preenchido quando `available == false`
}

Sandbox_Profile :: struct {
    workspace:  string,
    state_root: string,
    network:    bool,
    // Diretórios do sistema montados somente-leitura. A lista final é filtrada
    // por `os.exists`: montar caminho inexistente faz o `bwrap` falhar com
    // erro obscuro (Alpine não tem /lib64, sistemas 32-bit também não).
    host_dirs: []string,
}

// Caminhos que o sandbox tenta montar ro, na ordem em que aparecem no argv.
DEFAULT_HOST_DIRS := [?]string{ "/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc" }

sandbox_mode_from_env :: proc() -> Sandbox_Mode {
    raw, ok := os.lookup_env("AGNT_SHELL_SANDBOX", context.temp_allocator)
    if !ok do return .Auto
    switch strings.to_lower(strings.trim_space(raw)) {
    case "off", "none", "disabled", "0":
        return .Off
    case "required", "on", "strict", "1":
        return .Required
    case "", "auto":
        return .Auto
    }
    // Valor desconhecido: `auto` é o padrão seguro e o aviso sai no boot.
    fmt.printf("[Sandbox] AGNT_SHELL_SANDBOX=%q não reconhecido; usando 'auto'.\n", raw)
    return .Auto
}

sandbox_mode_name :: proc(mode: Sandbox_Mode) -> string {
    switch mode {
    case .Auto:     return "auto"
    case .Off:      return "off"
    case .Required: return "required"
    }
    return "auto"
}

// Procura `bwrap` no PATH. Feito uma vez no boot: são centenas de comandos por
// sessão, e um `which` por comando é fork desnecessário.
sandbox_detect :: proc(mode: Sandbox_Mode) -> Sandbox_Plan {
    plan := Sandbox_Plan{ mode = mode }

    if path, found := find_in_path("bwrap"); found {
        plan.bwrap = path
        plan.available = true
        return plan
    }

    plan.available = false
    // `strings.clone`: este campo é liberado em `destroy_execution_tools`.
    // Guardar o literal aqui e dar `delete` nele depois é segfault — foi o que
    // aconteceu na primeira versão (e o compilador não ajuda, porque `string`
    // não carrega a informação de dono).
    plan.reason = strings.clone("bwrap não encontrado no PATH")
    return plan
}

find_in_path :: proc(name: string) -> (path: string, found: bool) {
    env_path, has_path := os.lookup_env("PATH", context.temp_allocator)
    if !has_path do return "", false

    rest := env_path
    for len(rest) > 0 {
        sep := strings.index_byte(rest, ':')
        dir := rest
        if sep >= 0 {
            dir = rest[:sep]
            rest = rest[sep + 1:]
        } else {
            rest = ""
        }
        if len(dir) == 0 do dir = "."
        candidate := strings.concatenate({dir, "/", name}, context.temp_allocator)
        if info, err := os.stat(candidate, context.temp_allocator); err == nil {
            // Executável e não diretório. `os.stat` não expõe o tipo de forma
            // direta aqui, então um `open` como diretório é o teste barato:
            // diretório abre com sucesso mas não deveria ser tratado como bwrap.
            if info.size > 0 && !is_directory(candidate) {
                return strings.clone(candidate), true
            }
        }
    }
    return "", false
}

is_directory :: proc(path: string) -> bool {
    // `os.open` + `read_dir` com `-1` só funciona em diretório; errar é o
    // caminho comum (arquivo), então não vale alocar.
    handle, err := os.open(path)
    if err != nil do return false
    defer os.close(handle)
    _, read_err := os.read_dir(handle, 0, context.temp_allocator)
    return read_err == nil
}

// Monta o argv do sandbox. Função pura: o teste compara a lista inteira sem
// precisar de `bwrap` instalado (que é exatamente o caso deste ambiente).
sandbox_build_argv :: proc(
    plan: Sandbox_Plan,
    command: string,
    profile: Sandbox_Profile,
) -> []string {
    argv := make([dynamic]string)

    append(&argv, plan.bwrap)
    append(&argv, "--unshare-all")     // net, pid, ipc, uts, cgroup, user
    if profile.network {
        append(&argv, "--share-net")   // a rede do host volta, sob pedido
    }
    append(&argv, "--die-with-parent") // agente morre → sandbox morre
    append(&argv, "--new-session")     // TIOCSTI não injeta no pai
    append(&argv, "--proc", "/proc")
    append(&argv, "--dev", "/dev")

    dirs := profile.host_dirs if len(profile.host_dirs) > 0 else DEFAULT_HOST_DIRS[:]
    for dir in dirs {
        if !os.exists(dir) do continue
        append(&argv, "--ro-bind", dir, dir)
    }

    // Workspace: o único caminho gravável.
    if len(profile.workspace) > 0 && os.exists(profile.workspace) {
        append(&argv, "--bind", profile.workspace, "/workspace")
        append(&argv, "--chdir", "/workspace")
        append(&argv, "--setenv", "HOME", "/workspace")
    }

    // Diretório de estado: SOMENTE LEITURA, e nunca por cima do workspace.
    if len(profile.state_root) > 0 && os.exists(profile.state_root) &&
       !strings.has_prefix(profile.workspace, profile.state_root) {
        append(&argv, "--ro-bind", profile.state_root, "/agnt")
    }

    append(&argv, "--", "bash", "-c", command)
    return argv[:]
}

// Mensagem única usada tanto pela recusa do comando quanto pelo aviso de boot.
sandbox_refusal_message :: proc(plan: Sandbox_Plan) -> string {
    switch plan.mode {
    case .Off:
        return ""
    case .Required:
        return fmt.aprintf(
            "[Sandbox] run_shell_command recusado: modo 'required' e {0}.\n" +
            "          Instale bubblewrap (ou ajuste AGNT_SHELL_SANDBOX=auto).", plan.reason)
    case .Auto:
    }
    return fmt.aprintf(
        "[Sandbox] run_shell_command recusado: {0}.\n" +
        "          Instale bubblewrap, ou defina AGNT_SHELL_SANDBOX=off para rodar SEM isolamento.\n" +
        "          (Com 'off' o comando tem rede e lê toda a sua $HOME.)", plan.reason)
}
