package agnt_core

import "core:time"
import "core:sys/posix"

// Encerramento limpo ao receber SIGTERM/SIGINT.
//
// Antes: o processo morria no meio do turno. Arquivo temporário ficava, o
// SQLite não recebia `wal_checkpoint` e a mensagem em processamento sumia sem
// nada no log. Com `Restart=always` no systemd isso virava "reprocessou ou
// perdeu?".
//
// Desenho (RFC 002 §2.2): o handler de sinal só liga uma flag e fecha o stdin
// do CLI (para o `readline` retornar EOF). O laço do agente percebe a flag na
// próxima fronteira, termina o turno corrente e chama `shutdown_run`.
//
// Segundo sinal = saída imediata: um `systemctl stop` não pode ficar pendurado.

STOP_MAX_WAIT :: 30 * time.Second

// Callbacks de limpeza, em ordem LIFO (o último registrado roda primeiro, como
// `defer`). Capacidade fixa: são poucos e conhecidos, e um array evita alocar
// dentro do caminho de saída.
MAX_SHUTDOWN_HOOKS :: 8

Shutdown_State :: struct {
    hooks:  [MAX_SHUTDOWN_HOOKS]proc(),
    count:  int,
    ran:    bool,
}

shutdown_state: Shutdown_State
stop_flag: bool // escrito pelo handler, lido pelo laço

// Registra um callback. Não é thread-safe de propósito: é chamado na
// inicialização, antes de qualquer thread.
shutdown_register :: proc(f: proc()) {
    if shutdown_state.count >= MAX_SHUTDOWN_HOOKS do return
    shutdown_state.hooks[shutdown_state.count] = f
    shutdown_state.count += 1
}

// Roda todos os hooks uma vez só. Idempotente: o laço pode chamar e o caminho
// de saída chamar de novo.
shutdown_run :: proc() {
    if shutdown_state.ran do return
    shutdown_state.ran = true
    for i := shutdown_state.count - 1; i >= 0; i -= 1 {
        if shutdown_state.hooks[i] != nil {
            shutdown_state.hooks[i]()
        }
    }
}

stop_requested :: proc() -> bool {
    return stop_flag
}

// Handler async-signal-safe: só escrita de flag e close(0). Nada de alocar,
// nada de fmt.
signal_handler :: proc "c" (sig: posix.Signal) {
    _ = sig
    if stop_flag {
        // Segundo sinal: sair agora. `_exit` não roda atexit nem flusha.
        posix._exit(130)
    }
    stop_flag = true
    posix.close(0) // faz o readline do CLI retornar EOF
}

install_signal_handlers :: proc() {
    sa := posix.sigaction_t{}
    sa.sa_handler = signal_handler
    posix.sigemptyset(&sa.sa_mask)
    sa.sa_flags = {.RESTART}
    posix.sigaction(.SIGTERM, &sa, nil)
    posix.sigaction(.SIGINT, &sa, nil)
}
