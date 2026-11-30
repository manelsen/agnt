package agnt_core

import "core:fmt"
import "core:os"
import "core:time"

// Relógio de um turno.
//
// O que existia antes: `MAX_TOOL_ITERATIONS` limitava o número de ciclos de
// tool, não o tempo. Com provider lento (3 tentativas x 180 s) um turno podia
// passar de uma hora sem o usuário ver nada — o bot parecia travado.
//
// O prazo é checado nas FRONTEIRAS do turno (antes de chamar o provedor, antes
// de rodar tool calls), nunca no meio de uma requisição: cancelar no meio deixa
// o histórico com um `tool_call` sem resultado, que a API rejeita no envio
// seguinte. Consequência aceita: o pior caso real é
// `prazo + duração de uma requisição`.
//
// Ver docs/RFC-002-deadline-e-parada-limpa.md §2.1.
Turn_Clock :: struct {
    started:  time.Time,
    deadline: time.Duration, // 0 = sem limite (escape explícito)
}

// Prazo padrão de um turno.
TURN_DEADLINE_DEFAULT :: 600 * time.Second

turn_clock_begin :: proc(deadline: time.Duration) -> Turn_Clock {
    return Turn_Clock{ started = time.now(), deadline = deadline }
}

// Devolve se o prazo já estourou e há quanto tempo o turno começou.
turn_clock_expired :: proc(c: ^Turn_Clock) -> (expired: bool, elapsed: time.Duration) {
    elapsed = time.since(c.started)
    if c.deadline <= 0 do return false, elapsed
    return elapsed >= c.deadline, elapsed
}

// Lê `AGNT_TURN_DEADLINE` (segundos). Ausente = padrão. "0" ou negativo = sem
// limite. Valor inválido = padrão, com aviso: errar para o lado de ter prazo é
// mais seguro do que errar para o lado de não ter.
turn_deadline_from_env :: proc() -> time.Duration {
    raw, ok := os.lookup_env("AGNT_TURN_DEADLINE", context.temp_allocator)
    if !ok do return TURN_DEADLINE_DEFAULT
    if len(raw) == 0 do return TURN_DEADLINE_DEFAULT

    seconds := 0
    negative := false
    i := 0
    if raw[0] == '-' {
        negative = true
        i = 1
    }
    if i >= len(raw) do return TURN_DEADLINE_DEFAULT
    for ; i < len(raw); i += 1 {
        if raw[i] < '0' || raw[i] > '9' {
            fmt.printf("[Config] AGNT_TURN_DEADLINE inválido (%q); usando %v.\n",
                raw, TURN_DEADLINE_DEFAULT)
            return TURN_DEADLINE_DEFAULT
        }
        seconds = seconds * 10 + int(raw[i] - '0')
    }
    if negative || seconds == 0 do return 0
    return time.Duration(seconds) * time.Second
}
