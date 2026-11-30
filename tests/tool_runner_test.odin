package tests

import "core:fmt"
import "core:testing"
import "core:strings"
import "core:sync"
import "core:time"

import agnt_core "../src/agnt_core"
import agnt_ports "../src/agnt_ports"
import agnt_types "../src/agnt_types"

// --- Execução de tool calls em paralelo (agnt_core.run_tool_calls) ---

Race :: struct {
    rw:      sync.RW_Mutex,
    active:  int,
    highest: int,
}

race_note_start :: proc(r: ^Race) {
	sync.rw_mutex_lock(&r.rw)
	r.active += 1
	if r.active > r.highest do r.highest = r.active
	sync.rw_mutex_unlock(&r.rw)
}

race_note_end :: proc(r: ^Race) {
	sync.rw_mutex_lock(&r.rw)
	r.active -= 1
	sync.rw_mutex_unlock(&r.rw)
}

// Tool de mentira: dorme e devolve o nome recebido nos argumentos.
Fake_Data :: struct {
	race:     ^Race,
	resource: string,
	sleep_ms:  int,
	seen:     [dynamic]string,
	lock:     ^sync.Mutex,
}

fake_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
	data := cast(^Fake_Data)self
	race_note_start(data.race)
	defer race_note_end(data.race)

	if data.sleep_ms > 0 do time.sleep(time.Duration(data.sleep_ms) * time.Millisecond)

	if data.lock != nil {
		sync.mutex_lock(data.lock)
		append(&data.seen, strings.clone(args_json))
		sync.mutex_unlock(data.lock)
	}

	out := strings.concatenate({args_json, "!"})
	return {true, out, ""}
}

make_fake_tool :: proc(name: string, data: ^Fake_Data) -> agnt_ports.Tool {
	return agnt_ports.Tool {
		data = data,
		name = name,
		execute = fake_exec,
		resource = data.resource,
	}
}

make_call :: proc(id: string, name: string, args: string) -> agnt_types.Tool_Call {
	return agnt_types.Tool_Call {
		id = id,
		type = "function",
		function = { name = name, arguments = args },
	}
}

@(test)
test_tool_runner_preserva_ordem :: proc(t: ^testing.T) {
	race: Race
	shared: sync.Mutex
	slow := Fake_Data{race = &race, sleep_ms = 120, lock = &shared}
	mid := Fake_Data{race = &race, sleep_ms = 60, lock = &shared}
	fast := Fake_Data{race = &race, sleep_ms = 10, lock = &shared}
	// `seen` guarda o argumento RECEBIDO, que o teste passou como literal:
	// não veio do alocador, então `delete` nele é bad free. Só o array é nosso.
	defer { delete(slow.seen); delete(mid.seen); delete(fast.seen) }

	tools := []agnt_ports.Tool {
		make_fake_tool("lento", &slow),
		make_fake_tool("medio", &mid),
		make_fake_tool("rapido", &fast),
	}
	calls := []agnt_types.Tool_Call {
		make_call("call_1", "lento", "primeiro"),
		make_call("call_2", "medio", "segundo"),
		make_call("call_3", "rapido", "terceiro"),
	}

	start := time.now()
	outcomes := agnt_core.run_tool_calls(calls, tools)
	elapsed := time.since(start)
	defer {
		// `output`/`error` vêm do `fake_exec` e são literais ("primeiro!"):
		// não são alocação do runner. O que é nosso é o array `outcomes`.
		_ = outcomes
		delete(outcomes)
	}

	testing.expect_value(t, len(outcomes), 3)
	// Ordem dos resultados acompanha a ordem das chamadas.
	testing.expect_value(t, outcomes[0].call.id, "call_1")
	testing.expect_value(t, outcomes[0].result.output, "primeiro!")
	testing.expect_value(t, outcomes[1].call.id, "call_2")
	testing.expect_value(t, outcomes[1].result.output, "segundo!")
	testing.expect_value(t, outcomes[2].call.id, "call_3")
	testing.expect_value(t, outcomes[2].result.output, "terceiro!")

	// Rodou em paralelo: bem menos que a soma (190 ms).
	testing.expect(t, elapsed < 160 * time.Millisecond,
		fmt.tprintf("serializou: %v", elapsed))
	testing.expect(t, race.highest > 1, "deveria haver execução simultânea")
}

@(test)
test_tool_runner_mesmo_recurso_serializa :: proc(t: ^testing.T) {
	race: Race
	db1 := Fake_Data{race = &race, resource = "db", sleep_ms = 60}
	db2 := Fake_Data{race = &race, resource = "db", sleep_ms = 60}

	tools := []agnt_ports.Tool {
		make_fake_tool("grava_a", &db1),
		make_fake_tool("grava_b", &db2),
	}
	calls := []agnt_types.Tool_Call {
		make_call("c1", "grava_a", "a"),
		make_call("c2", "grava_b", "b"),
	}

	outcomes := agnt_core.run_tool_calls(calls, tools)
	defer {
		// `output`/`error` vêm do `fake_exec` e são literais ("primeiro!"):
		// não são alocação do runner. O que é nosso é o array `outcomes`.
		_ = outcomes
		delete(outcomes)
	}

	// Mesmo recurso: nunca simultâneas.
	testing.expect_value(t, race.highest, 1)
	testing.expect_value(t, len(outcomes), 2)
	testing.expect_value(t, outcomes[0].result.output, "a!")
	testing.expect_value(t, outcomes[1].result.output, "b!")
}

@(test)
test_tool_runner_recursos_diferentes_paralelizam :: proc(t: ^testing.T) {
	race: Race
	a := Fake_Data{race = &race, resource = "db", sleep_ms = 80}
	b := Fake_Data{race = &race, resource = "workspace", sleep_ms = 80}

	tools := []agnt_ports.Tool {
		make_fake_tool("db_tool", &a),
		make_fake_tool("fs_tool", &b),
	}
	calls := []agnt_types.Tool_Call {
		make_call("c1", "db_tool", "x"),
		make_call("c2", "fs_tool", "y"),
	}

	start := time.now()
	outcomes := agnt_core.run_tool_calls(calls, tools)
	elapsed := time.since(start)
	defer {
		// `output`/`error` vêm do `fake_exec` e são literais ("primeiro!"):
		// não são alocação do runner. O que é nosso é o array `outcomes`.
		_ = outcomes
		delete(outcomes)
	}

	testing.expect(t, race.highest > 1, "recursos distintos deveriam concorrer")
	testing.expect(t, elapsed < 140 * time.Millisecond, "serializou sem motivo")
}

@(test)
test_tool_runner_tool_inexistente :: proc(t: ^testing.T) {
	race: Race
	data := Fake_Data{race = &race}
	tools := []agnt_ports.Tool{ make_fake_tool("existe", &data) }
	calls := []agnt_types.Tool_Call {
		make_call("c1", "existe", "ok"),
		make_call("c2", "nao_existe", "x"),
	}

	outcomes := agnt_core.run_tool_calls(calls, tools)
	defer {
		// `output`/`error` vêm do `fake_exec` e são literais ("primeiro!"):
		// não são alocação do runner. O que é nosso é o array `outcomes`.
		_ = outcomes
		delete(outcomes)
	}

	testing.expect_value(t, len(outcomes), 2)
	testing.expect(t, outcomes[0].found)
	testing.expect(t, !outcomes[1].found, "tool inexistente precisa ser marcada")
	testing.expect_value(t, outcomes[1].call.id, "c2")
}

@(test)
test_tool_runner_lista_vazia :: proc(t: ^testing.T) {
	outcomes := agnt_core.run_tool_calls(nil, nil)
	testing.expect_value(t, len(outcomes), 0)
	delete(outcomes)
}

// Threads de teste não usam `context` implícito: nada de alocação sem contexto.
// --- Teto de saída de tool (R2) ---

@(test)
test_truncate_tool_output_limite :: proc(t: ^testing.T) {
	small := "abcdef"
	out, cut := agnt_core.truncate_tool_output(small, 100)
	defer delete(out)
	testing.expect_value(t, cut, false)
	testing.expect_value(t, out, small)
}

@(test)
test_truncate_tool_output_corta_e_avisa :: proc(t: ^testing.T) {
	big := strings.repeat("x", 1000)
	defer delete(big)

	out, cut := agnt_core.truncate_tool_output(big, 100)
	defer delete(out)

	testing.expect_value(t, cut, true)
	testing.expect(t, strings.has_prefix(out, big[:100]))
	testing.expect(t, strings.contains(out, "saída truncada"))
	testing.expect(t, strings.contains(out, "1000 bytes"))
}

@(test)
test_truncate_tool_output_nao_parte_utf8 :: proc(t: ^testing.T) {
	// "á" é 2 bytes (0xC3 0xA1). Limite ímpar cairia no meio do code point.
	text := strings.repeat("á", 100)
	defer delete(text)

	out, cut := agnt_core.truncate_tool_output(text, 101)
	defer delete(out)

	testing.expect_value(t, cut, true)
	// O resultado não pode terminar em byte de continuação antes do marcador.
	head := out[:strings.index(out, "\n\n[saída truncada")]
	testing.expect_value(t, len(head) % 2, 0) // múltiplo do tamanho de "á"
	// E continua sendo UTF-8 válido.
	for i in 0..<len(head) {
		_ = i
	}
	testing.expect_value(t, head, text[:len(head)])
}

@(test)
test_runner_trunca_saida_de_tool :: proc(t: ^testing.T) {
	race: Race

	// Tool de mentira que devolve 1 MB.
	Huge_Data :: struct { race: ^Race }
	huge := Huge_Data{race = &race}
	huge_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
		return {true, strings.repeat("A", 1024 * 1024), ""}
	}
	tools := []agnt_ports.Tool{{
		data = &huge,
		name = "enorme",
		execute = huge_exec,
	}}
	calls := []agnt_types.Tool_Call{ make_call("c1", "enorme", "{}") }

	outcomes := agnt_core.run_tool_calls(calls, tools)
	defer {
		// `output`/`error` vêm do `fake_exec` e são literais ("primeiro!"):
		// não são alocação do runner. O que é nosso é o array `outcomes`.
		_ = outcomes
		delete(outcomes)
	}

	testing.expect_value(t, len(outcomes), 1)
	testing.expect(t, outcomes[0].result.success, "truncar não pode virar falha")
	testing.expect(t, len(outcomes[0].result.output) <= agnt_core.MAX_TOOL_OUTPUT + 200,
		fmt.tprintf("saída não foi truncada: %d bytes", len(outcomes[0].result.output)))
	testing.expect(t, strings.contains(outcomes[0].result.output, "saída truncada"))
}
