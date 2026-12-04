package tools

import "../../agnt_util"
import "core:fmt"
import "core:os"
import "core:path/filepath"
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
    prlimit:   string, // caminho de `prlimit`; "" = sem tetos de recurso
    prlimit_found: bool,
}

// Teto de recursos por comando. Zero significa "sem teto".
//
// Por que `prlimit` e não cgroup: medido neste ambiente, criar cgroup exige
// root (`mkdir /sys/fs/cgroup/x` → EACCES; `systemd-run --user` → "Failed to
// connect to bus"; nenhum `cgroup.subtree_control` gravável). `prlimit` faz a
// mesma coisa que o kernel já garante por processo, sem privilégio nenhum:
//
//   prlimit --as=20M python3 -c 'bytearray(100*1024*1024)'  → MemoryError
//   prlimit --data=20M (mesmo teste, tocando a memória)      → MemoryError
//   prlimit --cpu=1  (laço infinito)                         → morre em 1,00 s
//
// A diferença que importa: RLIMIT por processo não pega um `fork` que gera
// filhos. Para o caso real (um comando de shell que estoura), pega. Para
// multi-tenant de verdade, cgroup continua sendo o caminho — e continua
// exigindo root.
Resource_Limits :: struct {
    memory_mb: int, // RLIMIT_AS e RLIMIT_DATA — teto de espaço de endereço
    cpu_secs:  int, // RLIMIT_CPU — segundos de CPU, não de relógio
}

Sandbox_Profile :: struct {
    workspace:  string,
    state_root: string,
    network:    bool,
    limits:     Resource_Limits,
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
    lower := strings.to_lower(strings.trim_space(raw))
    defer delete(lower)
    switch lower {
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

// Teto de CPU padrão de um comando de shell. Memória fica sem teto por padrão
// (`0`): o agente já roda sob `--die-with-parent`, e um teto de memória baixo
// demais quebraria builds legítimos sem aviso. Quem quer teto pede.
DEFAULT_CPU_LIMIT_SECS :: 300

// Lê `AGNT_SHELL_MEMORY_MB` e `AGNT_SHELL_CPU_SECS`. Valores inválidos ou
// negativos viram "sem teto" com aviso — não vale recusar o comando por causa
// de uma variável de ambiente mal digitada.
sandbox_limits_from_env :: proc() -> Resource_Limits {
    limits := Resource_Limits{ cpu_secs = DEFAULT_CPU_LIMIT_SECS }

    if raw, ok := os.lookup_env("AGNT_SHELL_MEMORY_MB", context.temp_allocator); ok {
        if mb, parsed := parse_positive_int(raw); parsed {
            limits.memory_mb = mb
        } else {
            fmt.printf("[Sandbox] AGNT_SHELL_MEMORY_MB=%q inválido; memória sem teto.\n", raw)
        }
    }
    if raw, ok := os.lookup_env("AGNT_SHELL_CPU_SECS", context.temp_allocator); ok {
        if secs, parsed := parse_positive_int(raw); parsed {
            limits.cpu_secs = secs
        } else {
            fmt.printf("[Sandbox] AGNT_SHELL_CPU_SECS=%q inválido; usando %d.\n", raw, DEFAULT_CPU_LIMIT_SECS)
        }
    }
    return limits
}

// Aceita só dígitos. `strconv` existe no core, mas o caso aqui é trivial e a
// função fica testável sem depender de comportamento de wrapper.
parse_positive_int :: proc(raw: string) -> (value: int, ok: bool) {
    text := strings.trim_space(raw)
    if len(text) == 0 do return 0, false
    n := 0
    for ch in text {
        if ch < '0' || ch > '9' do return 0, false
        n = n * 10 + int(ch - '0')
        if n > 1_000_000 do return 0, false // teto absurdo: rejeita em vez de aceitar
    }
    if n <= 0 do return 0, false
    return n, true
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

    // Resolvido uma vez no boot, como o `bwrap`: um `which` por comando é fork
    // desnecessário. Ausente, os tetos simplesmente não entram no argv.
    if path, found := find_in_path("prlimit"); found {
        plan.prlimit = path
        plan.prlimit_found = true
    }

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
    return agnt_util.find_in_path(name, context.allocator)
}

// Prefixo `prlimit ... --` para o comando. Função pura: o teste compara a lista
// sem precisar de `prlimit` no PATH.
//
// `prlimit` fica FORA do bwrap de propósito: é ferramenta do host e o bwrap
// monta `/usr` read-only. Estando fora, o limite vale para o sandbox inteiro,
// incluindo o próprio `bwrap`.
//
// Sem `prlimit` no PATH (ou sem tetos configurados), devolve lista vazia — o
// comando roda sem limite, e quem chamou já foi avisado no boot.
sandbox_limits_argv :: proc(plan: Sandbox_Plan, limits: Resource_Limits) -> []string {
    argv := make([dynamic]string)
    if !plan.prlimit_found do return argv[:]
    if limits.memory_mb <= 0 && limits.cpu_secs <= 0 do return argv[:]

    // Todo elemento devolvido é do chamador: `strings_slice_destroy` libera
    // cada string e depois o array. Emprestar `plan.prlimit` fazia o destroy
    // tocar memória do plano (bad free).
    append(&argv, strings.clone(plan.prlimit))
    if limits.memory_mb > 0 {
        // Bytes explícitos, NÃO sufixo `M`: medido, o `prlimit` do util-linux
        // 2.38 interpreta `--as=64M` como 64 BYTES. O processo morre com
        // SIGSEGV no carregamento do interpretador — um limite de 64 bytes
        // mata até o `/bin/true` — e o sintoma parece falta de memória da
        // máquina, não unidade errada. Com o inteiro em bytes o limite vira
        // `MemoryError` limpo, que é o que se quer.
        bytes := limits.memory_mb * 1024 * 1024
        // AS e DATA juntos: AS pega mmap, DATA pega brk/malloc. Medido: os dois
        // sozinhos já estouram; juntos cobrem os dois caminhos de alocação.
        append(&argv, fmt.aprintf("--as=%d", bytes))
        append(&argv, fmt.aprintf("--data=%d", bytes))
    }
    if limits.cpu_secs > 0 {
        append(&argv, fmt.aprintf("--cpu=%d", limits.cpu_secs))
    }
    append(&argv, strings.clone("--"))
    return argv[:]
}

// Acrescenta uma cópia. O array devolvido é dono de cada elemento.
argv_push_clone :: proc(argv: ^[dynamic]string, value: string) {
    append(argv, strings.clone(value))
}

// Monta o argv do sandbox. Função pura: o teste compara a lista inteira sem
// precisar de `bwrap` instalado (que é exatamente o caso deste ambiente).
sandbox_build_argv :: proc(
    plan: Sandbox_Plan,
    command: string,
    profile: Sandbox_Profile,
) -> []string {
    argv := make([dynamic]string)

    // `sandbox_limits_argv` já devolve elementos alocados: a posse dos
    // elementos é transferida para o argv final, e só o array é liberado.
    limits_argv := sandbox_limits_argv(plan, profile.limits)
    defer delete(limits_argv)
    for arg in limits_argv {
        append(&argv, arg)
    }

    argv_push_clone(&argv, plan.bwrap)
    argv_push_clone(&argv, "--unshare-all")     // net, pid, ipc, uts, cgroup, user
    if profile.network {
        argv_push_clone(&argv, "--share-net")   // a rede do host volta, sob pedido
    }
    argv_push_clone(&argv, "--die-with-parent") // agente morre → sandbox morre
    argv_push_clone(&argv, "--new-session")     // TIOCSTI não injeta no pai
    // `--unshare-all` isola rede/PID/mounts, mas NÃO limpa o ambiente. Sem
    // `--clearenv`, o bwrap herda SSH_CONNECTION, SSH_TTY, PI_SESSION_FILE e
    // outras variáveis do operador. Só o necessário é recolocado abaixo.
    argv_push_clone(&argv, "--clearenv")
    argv_push_clone(&argv, "--setenv")
    argv_push_clone(&argv, "PATH")
    argv_push_clone(&argv, "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
    argv_push_clone(&argv, "--setenv")
    argv_push_clone(&argv, "LANG")
    argv_push_clone(&argv, "C.UTF-8")
    argv_push_clone(&argv, "--setenv")
    argv_push_clone(&argv, "TERM")
    argv_push_clone(&argv, "xterm-256color")
    argv_push_clone(&argv, "--proc")
    argv_push_clone(&argv, "/proc")
    argv_push_clone(&argv, "--dev")
    argv_push_clone(&argv, "/dev")
    // /tmp privado: compiladores e ferramentas precisam de um tmp gravável;
    // o tmpfs do bwrap não expõe o /tmp do host.
    argv_push_clone(&argv, "--tmpfs")
    argv_push_clone(&argv, "/tmp")
    argv_push_clone(&argv, "--setenv")
    argv_push_clone(&argv, "TMPDIR")
    argv_push_clone(&argv, "/tmp")

    dirs := profile.host_dirs if len(profile.host_dirs) > 0 else DEFAULT_HOST_DIRS[:]
    for dir in dirs {
        if !os.exists(dir) do continue
        argv_push_clone(&argv, "--ro-bind")
        argv_push_clone(&argv, dir)
        argv_push_clone(&argv, dir)
    }

    // `--share-net` devolve as rotas, mas não o /run: /etc/resolv.conf é um
    // symlink para /run/systemd/resolve/stub-resolv.conf. Sem este bind, DNS
    // continua falhando mesmo com a rede liberada.
    if profile.network && os.exists("/run/systemd/resolve") {
        argv_push_clone(&argv, "--ro-bind")
        argv_push_clone(&argv, "/run/systemd/resolve")
        argv_push_clone(&argv, "/run/systemd/resolve")
    }

    // Workspace: o único caminho gravável.
    if len(profile.workspace) > 0 && os.exists(profile.workspace) {
        argv_push_clone(&argv, "--bind")
        argv_push_clone(&argv, profile.workspace)
        argv_push_clone(&argv, "/workspace")
        argv_push_clone(&argv, "--chdir")
        argv_push_clone(&argv, "/workspace")
        argv_push_clone(&argv, "--setenv")
        argv_push_clone(&argv, "HOME")
        argv_push_clone(&argv, "/workspace")

        // Estado operacional que mora no workspace (SQLite e offset do
        // Telegram) não pode ser reescrito por um comando de shell. O agente
        // continua com as tools de memória; o shell só enxerga leitura.
        state_files := [?]string{"memory.db", "memory.db-wal", "memory.db-shm", "telegram_offset"}
        for name in state_files {
            source, _ := filepath.join({profile.workspace, name}, context.allocator)
            if os.exists(source) {
                target := fmt.aprintf("/workspace/%s", name)
                argv_push_clone(&argv, "--ro-bind")
                argv_push_clone(&argv, source)
                argv_push_clone(&argv, target)
                delete(target)
            }
            delete(source)
        }
    }

    // Diretório de estado: SOMENTE LEITURA, e nunca por cima do workspace.
    if len(profile.state_root) > 0 && os.exists(profile.state_root) &&
       !strings.has_prefix(profile.workspace, profile.state_root) {
        argv_push_clone(&argv, "--ro-bind")
        argv_push_clone(&argv, profile.state_root)
        argv_push_clone(&argv, "/agnt")
    }

    argv_push_clone(&argv, "--")
    argv_push_clone(&argv, "bash")
    argv_push_clone(&argv, "-c")
    argv_push_clone(&argv, command)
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
