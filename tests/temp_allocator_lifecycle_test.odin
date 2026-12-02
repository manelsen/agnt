package tests

import "core:fmt"
import "core:mem"
import "core:os"
import "core:testing"
import "core:time"

import core "../src/agnt_core"
import ports "../src/agnt_ports"
import types "../src/agnt_types"

Lifecycle_Channel :: struct {
    remaining: int,
    sent:      int,
}

lifecycle_poll :: proc(self: rawptr) -> (types.Message, bool) {
    c := cast(^Lifecycle_Channel)self
    if c.remaining <= 0 do return {}, false
    c.remaining -= 1
    return types.Message {
        role       = .User,
        content    = fmt.aprintf("turno %d com memória estática", c.remaining),
        timestamp  = time.now(),
        tool_calls = make([dynamic]types.Tool_Call),
    }, true
}

lifecycle_send :: proc(self: rawptr, msg: types.Message) -> bool {
    _ = msg
    c := cast(^Lifecycle_Channel)self
    c.sent += 1
    return true
}

lifecycle_is_closed :: proc(self: rawptr) -> bool {
    c := cast(^Lifecycle_Channel)self
    return c.remaining <= 0
}

Lifecycle_Provider :: struct {
    calls: int,
}

lifecycle_complete :: proc(
    self: rawptr,
    session: ^types.Session,
    tools: []ports.Tool,
    extra_system: []types.Message,
) -> (types.Message, bool) {
    _ = session
    _ = tools
    p := cast(^Lifecycle_Provider)self
    p.calls += 1

    // Simula alocações temporárias típicas de um provider (header, URL, formatação)
    // e lê extra_system para provar que continua válido durante o turno.
    _ = fmt.tprintf("req-%d-extra-%d", p.calls, len(extra_system))
    return types.Message {
        role       = .Assistant,
        content    = fmt.aprintf("ok-%d", p.calls),
        timestamp  = time.now(),
        tool_calls = make([dynamic]types.Tool_Call),
    }, true
}

@(test)
test_agent_loop_recicla_temp_allocator_por_turno :: proc(t: ^testing.T) {
    // Roda 50 turnos em `agent_loop` com um Tracking_Allocator instalado como
    // `context.temp_allocator`. Prova duas coisas:
    //   1. ao final dos 50 turnos, `temp_allocator` volta a 0 bytes ocupados;
    //   2. todas as mensagens persistidas em `session.messages` continuam íntegras
    //      (nenhum ponteiro temporário escapou para a sessão).
    dir := "/tmp/agnt-temp-lifecycle-test"
    _ = os.remove_all(dir)
    _ = os.make_directory(dir)
    defer os.remove_all(dir)

    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)

    track: mem.Tracking_Allocator
    mem.tracking_allocator_init(&track, mem.dynamic_arena_allocator(&arena))
    defer mem.tracking_allocator_destroy(&track)

    orig_temp := context.temp_allocator
    context.temp_allocator = mem.tracking_allocator(&track)
    defer context.temp_allocator = orig_temp

    sess := types.Session {
        messages = make([dynamic]types.Message),
    }
    defer {
        for &m in sess.messages {
            core.free_message_strings(&m)
        }
        delete(sess.messages)
    }

    memory := core.Memory {
        entries = make([dynamic]core.Memory_Entry),
    }
    append(&memory.entries, core.Memory_Entry{
        key      = "identidade",
        content  = "memória estática para ativar build_memory_context em todo turno",
        category = .Core,
    })
    defer delete(memory.entries)

    ch := Lifecycle_Channel{ remaining = 50 }
    pr := Lifecycle_Provider{}

    agent := core.Agent {
        session = &sess,
        provider = ports.Provider {
            data     = &pr,
            complete = lifecycle_complete,
        },
        channel = ports.Channel {
            data      = &ch,
            poll      = lifecycle_poll,
            send      = lifecycle_send,
            is_closed = lifecycle_is_closed,
        },
        memory       = &memory,
        is_first_run = true,
        state_root   = dir,
    }

    core.agent_loop(&agent)

    testing.expect_value(t, pr.calls, 50)
    testing.expect_value(t, ch.sent, 50)
    testing.expect_value(t, track.current_memory_allocated, i64(0))
    testing.expect_value(t, len(track.allocation_map), 0)
    testing.expect(t, track.total_memory_allocated > 0, "turnos devem exercer temp_allocator")
    // Pico de um turno deve ficar bem abaixo do total acumulado em 50 turnos.
    testing.expect(t, track.peak_memory_allocated < track.total_memory_allocated / 5,
        "temp_allocator deveria reciclar a cada turno em vez de crescer linearmente")

    // Integridade da sessão após reciclagem: última mensagem deve ser "ok-50".
    testing.expect(t, len(sess.messages) > 0)
    last := sess.messages[len(sess.messages) - 1]
    testing.expect_value(t, last.content, "ok-50")
}
