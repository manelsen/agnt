package mcp

import "core:fmt"
import "core:sync"
import "core:time"

// Reconexão de um servidor que morreu.
//
// No máximo uma tentativa por janela: um servidor permanentemente fora do ar
// viraria laço de reconexão sem isso.

@(private)
server_reconnect :: proc(s: ^Server) -> bool {
    if s == nil || s.transport != .Stdio || len(s.command) == 0 do return false

    sync.mutex_lock(&s.reconnect_lock)
    defer sync.mutex_unlock(&s.reconnect_lock)

    if time.diff(s.last_reconnect_at, time.now()) < RECONNECT_COOLDOWN {
        return false
    }
    s.last_reconnect_at = time.now()

    fmt.printf("[MCP] tentando reconectar '%s'...\n", s.name)

    // Fecha o que sobrou da sessão anterior (processo, pipes, thread leitora e
    // pendentes que ficaram esperando).
    server_stop(s)

    // Nada de struct temporária: o estado é reconstruído em `s`, para que a
    // nova thread leitora aponte para o endereço que os chamadores já usam.
    if !stdio_spawn(s) {
        fmt.printf("[MCP] reconexão de '%s' falhou\n", s.name)
        return false
    }
    s.alive = true

    if !server_initialize(s) {
        fmt.printf("[MCP] reconexão de '%s' falhou no handshake\n", s.name)
        server_stop(s)
        return false
    }
    s.dead = false
    // O motivo antigo não vale para a sessão nova: libera com o alocador do
    // Server para não acumular motivo obsoleto nem vazar.
    sync.mutex_lock(&s.error_lock)
    if len(s.dead_reason) > 0 {
        delete(s.dead_reason, s.allocator)
        s.dead_reason = ""
    }
    sync.mutex_unlock(&s.error_lock)

    // Os tools remotos podem ter mudado entre as duas sessões.
    if mcp_refresh_tools(s) {
        fmt.printf("[MCP] '%s' reconectado\n", s.name)
        return true
    }

    fmt.printf("[MCP] '%s' reconectado, mas tools/list falhou\n", s.name)
    return true
}
