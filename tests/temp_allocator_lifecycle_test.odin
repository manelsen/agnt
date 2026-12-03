package tests

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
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
    // Roda 200 turnos em `agent_loop` com um Tracking_Allocator instalado como
    // `context.temp_allocator`. Prova duas coisas:
    //   1. ao final dos 200 turnos, `temp_allocator` volta a 0 bytes ocupados;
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

    ch := Lifecycle_Channel{ remaining = 200 }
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

    testing.expect_value(t, pr.calls, 200)
    testing.expect_value(t, ch.sent, 200)
    testing.expect_value(t, track.current_memory_allocated, i64(0))
    testing.expect_value(t, len(track.allocation_map), 0)
    testing.expect(t, track.total_memory_allocated > 0, "turnos devem exercer temp_allocator")
    // Pico de um turno deve ficar bem abaixo do total acumulado em 200 turnos.
    testing.expect(t, track.peak_memory_allocated < track.total_memory_allocated / 5,
        "temp_allocator deveria reciclar a cada turno em vez de crescer linearmente")

    // Integridade da sessão após reciclagem: última mensagem deve ser "ok-200".
    testing.expect(t, len(sess.messages) > 0)
    last := sess.messages[len(sess.messages) - 1]
    testing.expect_value(t, last.content, "ok-200")
}

// --- RFC 006 §3.7: dono das mensagens do agente ---
//
// `agent_loop` recebe a mensagem do canal, mas só a guarda na sessão no turno
// normal. Comando especial e notificação (falha, prazo, limite de tools) usam a
// mensagem e a descartam; sem `message_destroy` o `Tracking_Allocator` acusa o
// vazamento. Estes testes exercitam exatamente esses caminhos.

Own_Channel :: struct {
	content: string,
	sent:    int,
}

own_poll :: proc(self: rawptr) -> (types.Message, bool) {
	c := cast(^Own_Channel)self
	if len(c.content) == 0 do return {}, false
	content := c.content
	c.content = ""
	return types.Message {
		role       = .User,
		content    = strings.clone(content),
		timestamp  = time.now(),
		tool_calls = make([dynamic]types.Tool_Call),
	}, true
}

own_send :: proc(self: rawptr, msg: types.Message) -> bool {
	c := cast(^Own_Channel)self
	c.sent += 1
	return true
}

own_is_closed :: proc(self: rawptr) -> bool {
	c := cast(^Own_Channel)self
	return len(c.content) == 0
}

Own_Provider :: struct {
	calls:      int,
	last_error: string,
}

own_fail_complete :: proc(
	self: rawptr,
	session: ^types.Session,
	tools: []ports.Tool,
	extra_system: []types.Message,
) -> (types.Message, bool) {
	_ = session
	_ = tools
	_ = extra_system
	p := cast(^Own_Provider)self
	p.calls += 1
	return {}, false
}

own_fail_last_error :: proc(self: rawptr) -> string {
	p := cast(^Own_Provider)self
	return p.last_error
}

Own_Tool_State :: struct {
	calls: int,
}

own_tool_execute :: proc(self: rawptr, args_json: string) -> ports.Tool_Result {
	_ = args_json
	s := cast(^Own_Tool_State)self
	s.calls += 1
	return ports.Tool_Result {
		success = true,
		output  = fmt.aprintf("saida-%d", s.calls),
	}
}

own_tool_complete :: proc(
	self: rawptr,
	session: ^types.Session,
	tools: []ports.Tool,
	extra_system: []types.Message,
) -> (types.Message, bool) {
	_ = session
	_ = tools
	_ = extra_system
	p := cast(^Own_Provider)self
	p.calls += 1
	reply := types.Message {
		role       = .Assistant,
		content    = fmt.aprintf("rascunho-%d", p.calls),
		timestamp  = time.now(),
		tool_calls = make([dynamic]types.Tool_Call),
	}
	append(&reply.tool_calls, types.Tool_Call {
		id   = fmt.aprintf("call-%d", p.calls),
		type = strings.clone("function"),
		function = types.Tool_Function_Call {
			name      = strings.clone("own_tool"),
			arguments = strings.clone(`{}`),
		},
	})
	return reply, true
}

own_session :: proc() -> types.Session {
	return types.Session {
		messages = make([dynamic]types.Message),
	}
}

own_memory :: proc() -> core.Memory {
	return core.Memory {
		entries = make([dynamic]core.Memory_Entry),
	}
}

@(test)
test_agent_comandos_sem_vazamento :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	orig := context.allocator
	context.allocator = alloc
	defer context.allocator = orig

	for command in ([?]string{"/help", "/memory", "/bootstrap", "/exit"}) {
		sess := own_session()
		memory := own_memory()
		ch := Own_Channel{content = command}
		pr := Own_Provider{last_error = "nao deveria ser chamado"}

		agent := core.Agent {
			session  = &sess,
			provider = ports.Provider {
				data       = &pr,
				complete   = own_fail_complete,
				last_error = own_fail_last_error,
			},
			channel = ports.Channel {
				data      = &ch,
				poll      = own_poll,
				send      = own_send,
				is_closed = own_is_closed,
			},
			memory = &memory,
		}

		core.agent_loop(&agent)

		testing.expectf(t, pr.calls == 0, "%s nao pode chamar o provedor", command)
		testing.expect_value(t, ch.sent, 1)

		core.session_destroy(&sess)
		delete(memory.entries)
	}

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_agent_notificacoes_nao_vazam :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	orig := context.allocator
	context.allocator = alloc
	defer context.allocator = orig

	// Falha do provedor: a notificação é criada e enviada, não entra na sessão.
	{
		sess := own_session()
		memory := own_memory()
		ch := Own_Channel{content = "pergunta"}
		pr := Own_Provider{last_error = "falha simulada do provedor"}

		agent := core.Agent {
			session  = &sess,
			provider = ports.Provider {
				data       = &pr,
				complete   = own_fail_complete,
				last_error = own_fail_last_error,
			},
			channel = ports.Channel {
				data      = &ch,
				poll      = own_poll,
				send      = own_send,
				is_closed = own_is_closed,
			},
			memory = &memory,
		}
		core.agent_loop(&agent)

		testing.expect_value(t, pr.calls, 1)

		core.session_destroy(&sess)
		delete(memory.entries)
	}

	// Prazo estourado antes de chamar o provedor: outra notificação efêmera.
	{
		sess := own_session()
		memory := own_memory()
		ch := Own_Channel{content = "pergunta lenta"}
		pr := Own_Provider{last_error = "nao deveria ser chamado"}

		agent := core.Agent {
			session  = &sess,
			provider = ports.Provider {
				data       = &pr,
				complete   = own_fail_complete,
				last_error = own_fail_last_error,
			},
			channel = ports.Channel {
				data      = &ch,
				poll      = own_poll,
				send      = own_send,
				is_closed = own_is_closed,
			},
			memory        = &memory,
			turn_deadline = time.Duration(1),
		}
		core.agent_loop(&agent)

		testing.expect_value(t, pr.calls, 0)
		testing.expect_value(t, ch.sent, 1)

		core.session_destroy(&sess)
		delete(memory.entries)
	}

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_agent_limite_tools_libera_reply :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	orig := context.allocator
	context.allocator = alloc
	defer context.allocator = orig

	sess := own_session()
	memory := own_memory()
	tool_state := Own_Tool_State{}
	tools := make([dynamic]ports.Tool)
	append(&tools, ports.Tool {
		data    = &tool_state,
		name    = "own_tool",
		execute = own_tool_execute,
	})

	ch := Own_Channel{content = "use a tool para sempre"}
	pr := Own_Provider{}

	agent := core.Agent {
		session  = &sess,
		provider = ports.Provider {
			data     = &pr,
			complete = own_tool_complete,
		},
		channel = ports.Channel {
			data      = &ch,
			poll      = own_poll,
			send      = own_send,
			is_closed = own_is_closed,
		},
		memory = &memory,
		tools  = tools,
	}
	core.agent_loop(&agent)

	// Um round além do teto: a resposta desse round não entra na sessão e o
	// agente precisa destruí-la antes de sair.
	testing.expect_value(t, pr.calls, core.MAX_TOOL_ITERATIONS + 1)
	testing.expect_value(t, tool_state.calls, core.MAX_TOOL_ITERATIONS)

	core.session_destroy(&sess)
	delete(memory.entries)
	delete(tools)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}
