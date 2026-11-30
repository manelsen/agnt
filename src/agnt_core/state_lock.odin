package agnt_core

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"

// Trava de instância única sobre o diretório de estado.
//
// Dois agentes no mesmo `AGNT_HOME` disputam o mesmo bot do Telegram (um único
// `telegram_offset`), o mesmo SQLite e a mesma unidade systemd. A trava usa
// `flock`, e não um arquivo de PID, porque o kernel solta o `flock` no exit —
// inclusive em `kill -9`. Um arquivo de PID fica obsoleto e mente.
//
// Ver docs/RFC-002-deadline-e-parada-limpa.md §2.4.

State_Lock :: struct {
    fd:   linux.Fd,
    held: bool,
}

// Tenta obter a trava. Devolve `ok=false` e o PID do dono (0 se ilegível)
// quando outro processo já está rodando.
acquire_state_lock :: proc(dir: string) -> (lock: State_Lock, ok: bool, owner_pid: int) {
    if is_env_truthy("AGNT_ALLOW_MULTI") {
        return State_Lock{ fd = -1, held = false }, true, 0
    }

    path := fmt.aprintf("%s/.lock", dir)
    defer delete(path)
    // `ctprintf` aloca no temp allocator: liberar com `delete` dava bad free.
    // `clone_to_cstring` usa o allocator do contexto, e aí `delete` é correto.
    path_c := strings.clone_to_cstring(path, context.allocator)
    defer delete(path_c)

    // RDWR, não WRONLY: o perdedor da corrida precisa LER o PID do dono para a
    // mensagem dizer quem está rodando. Com WRONLY o `read` volta EBADF e o PID
    // saía 0.
    fd, open_errno := linux.open(path_c, {.CREAT, .RDWR, .CLOEXEC}, {.IRUSR, .IWUSR})
    if open_errno != .NONE {
        fmt.printf("[Init] Não consegui abrir a trava %s (%v); seguindo sem ela.\n", path, open_errno)
        return State_Lock{ fd = -1 }, true, 0
    }

    if flock_errno := linux.flock(fd, {.EX, .NB}); flock_errno != .NONE {
        // Perdeu a corrida: ler o PID do dono ajuda a mensagem.
        owner_pid = read_pid_from(fd)
        linux.close(fd)
        return State_Lock{ fd = -1 }, false, owner_pid
    }

    // Somos o dono: gravar o PID (truncando o que o anterior deixou).
    _ = linux.ftruncate(fd, 0)
    _, _ = linux.lseek(fd, 0, .SET)
    lid := fmt.aprintf("%d\n", os.get_pid())
    defer delete(lid)
    _, _ = linux.write(fd, transmute([]u8)lid)

    return State_Lock{ fd = fd, held = true }, true, 0
}

read_pid_from :: proc(fd: linux.Fd) -> int {
    buf: [32]u8
    _, _ = linux.lseek(fd, 0, .SET)
    n, _ := linux.read(fd, buf[:])
    if n <= 0 do return 0
    text := strings.trim_space(string(buf[:n]))
    if v, ok := strconv.parse_int(text); ok do return v
    return 0
}

// Não é obrigatório: o kernel solta no exit. Chamado no shutdown para o
// arquivo não ficar com PID velho de um processo que saiu limpo.
release_state_lock :: proc(lock: ^State_Lock) {
    if !lock.held do return
    _ = linux.ftruncate(lock.fd, 0)
    _ = linux.flock(lock.fd, {.UN})
    linux.close(lock.fd)
    lock.held = false
    lock.fd = -1
}

is_env_truthy :: proc(name: string) -> bool {
    v, ok := os.lookup_env(name, context.temp_allocator)
    return ok && len(v) > 0 && v != "0" && v != "false"
}
