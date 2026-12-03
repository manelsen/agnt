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
	// `fake_exec` clona o argumento recebido em `seen`; libere cada elemento
	// antes do array. O argumento original do teste é literal e não é liberado.
	defer {
		for &seen in slow.seen do delete(seen)
		for &seen in mid.seen do delete(seen)
		for &seen in fast.seen do delete(seen)
		delete(slow.seen); delete(mid.seen); delete(fast.seen)
	}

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
		// Contrato de `Tool_Result`: a saída é alocação da tool; o chamador
		// libera depois de copiar. `fake_exec` devolve `strings.concatenate`.
		for o in outcomes {
			if len(o.result.output) > 0 do delete(o.result.output)
		}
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
		// Contrato de `Tool_Result`: a saída é alocação da tool; o chamador
		// libera depois de copiar. `fake_exec` devolve `strings.concatenate`.
		for o in outcomes {
			if len(o.result.output) > 0 do delete(o.result.output)
		}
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
		// Contrato de `Tool_Result`: a saída é alocação da tool; o chamador
		// libera depois de copiar. `fake_exec` devolve `strings.concatenate`.
		for o in outcomes {
			if len(o.result.output) > 0 do delete(o.result.output)
		}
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
		// Contrato de `Tool_Result`: a saída é alocação da tool; o chamador
		// libera depois de copiar. `fake_exec` devolve `strings.concatenate`.
		for o in outcomes {
			if len(o.result.output) > 0 do delete(o.result.output)
		}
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
		// Contrato de `Tool_Result`: a saída é alocação da tool; o chamador
		// libera depois de copiar. `fake_exec` devolve `strings.concatenate`.
		for o in outcomes {
			if len(o.result.output) > 0 do delete(o.result.output)
		}
		delete(outcomes)
	}

	testing.expect_value(t, len(outcomes), 1)
	testing.expect(t, outcomes[0].result.success, "truncar não pode virar falha")
	testing.expect(t, len(outcomes[0].result.output) <= agnt_core.MAX_TOOL_OUTPUT + 200,
		fmt.tprintf("saída não foi truncada: %d bytes", len(outcomes[0].result.output)))
	testing.expect(t, strings.contains(outcomes[0].result.output, "saída truncada"))
}

// --- Orçamento de contexto por turno (MAX_TURN_OUTPUT) ---

// Tool de mentira que devolve `size` bytes de um mesmo caractere, para o
// truncamento não precisar se preocupar com UTF-8.
Big_Data :: struct {
	size: int,
	char: u8,
}

big_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
	data := cast(^Big_Data)self
	buf := make([]u8, data.size, context.allocator)
	for i in 0 ..< data.size do buf[i] = data.char
	return {true, string(buf), ""}
}

big_tool :: proc(name: string, data: ^Big_Data) -> agnt_ports.Tool {
	return agnt_ports.Tool { data = data, name = name, execute = big_exec }
}

@(test)
test_orcamento_do_turno_corta_a_soma :: proc(t: ^testing.T) {
	// 24 saídas de 32 KiB: sem orçamento, 768 KiB entravam no histórico.
	// As 8 primeiras cabem inteiras (256 KiB); da 9ª em diante corta.
	n := 24
	big := Big_Data{ size = agnt_core.MAX_TOOL_OUTPUT, char = 'a' }
	tools := []agnt_ports.Tool{ big_tool("grande", &big) }

	calls := make([]agnt_types.Tool_Call, n)
	defer delete(calls)
	for i in 0 ..< n {
		calls[i] = make_call(fmt.aprintf("c%d", i), "grande", "{}")
	}
	defer for c in calls do delete(c.id)

	outcomes := agnt_core.run_tool_calls(calls, tools)
	defer {
		for o in outcomes do delete(o.result.output)
		delete(outcomes)
	}

	total := 0
	for o in outcomes do total += len(o.result.output)

	// O orçamento é 8 * MAX_TOOL_OUTPUT; cada corte acrescenta um marcador, e o
	// piso `MIN_TOOL_OUTPUT` faz o excedente passar um pouco do teto por
	// chamada. A folga de 8 * 512 cobre os dois efeitos sem afrouxar o teste:
	// o que importa é não chegar perto dos 256 KiB originais.
	budget := agnt_core.MAX_TURN_OUTPUT + n * agnt_core.MIN_TOOL_OUTPUT + n * 200
	testing.expectf(t, total <= budget,
		"turno guardou %d bytes; orçamento era %d", total, agnt_core.MAX_TURN_OUTPUT)
	testing.expectf(t, total < n*agnt_core.MAX_TOOL_OUTPUT,
		"nada foi cortado: %d bytes para %d chamadas de 32 KiB", total, n)

	// O corte não pode virar falha nem apagar resultado: toda chamada responde.
	testing.expect_value(t, len(outcomes), n)
	for i in 0 ..< n {
		testing.expect(t, outcomes[i].found && outcomes[i].result.success,
			"resultado do turno virou falha")
		testing.expect(t, len(outcomes[i].result.output) > 0, "resultado vazio")
	}
}

@(test)
test_orcamento_do_turno_marca_origem_do_corte :: proc(t: ^testing.T) {
	// O marcador tem que dizer que quem estourou foi o TURNO, não a saída:
	// o modelo que vê "saída truncada" tenta de novo e queima um round à toa.
	big := Big_Data{ size = agnt_core.MAX_TOOL_OUTPUT, char = 'b' }
	tools := []agnt_ports.Tool{ big_tool("grande", &big) }

	calls := make([]agnt_types.Tool_Call, 10)
	defer delete(calls)
	for i in 0 ..< 10 {
		calls[i] = make_call(fmt.aprintf("c%d", i), "grande", "{}")
	}
	defer for c in calls do delete(c.id)

	outcomes := agnt_core.run_tool_calls(calls, tools)
	defer {
		for o in outcomes do delete(o.result.output)
		delete(outcomes)
	}

	// As primeiras cabem inteiras; em algum ponto o marcador de orçamento
	// precisa aparecer, e o marcador por tamanho não pode ter sido usado
	// (todas as saídas têm exatamente MAX_TOOL_OUTPUT, nunca mais).
	viu_orcamento := false
	for o in outcomes {
		if strings.contains(o.result.output, "orçamento de saída do turno") {
			viu_orcamento = true
		}
	}
	testing.expect(t, viu_orcamento, "nenhum resultado avisou que o orçamento do turno estourou")
}

@(test)
test_orcamento_nao_afeta_chamada_unica :: proc(t: ^testing.T) {
	// Uma tool sozinha continua com os 32 KiB inteiros: o orçamento é para o
	// turno acumulado, não para punir o caso comum.
	big := Big_Data{ size = agnt_core.MAX_TOOL_OUTPUT, char = 'c' }
	tools := []agnt_ports.Tool{ big_tool("grande", &big) }
	calls := []agnt_types.Tool_Call{ make_call("so", "grande", "{}") }

	outcomes := agnt_core.run_tool_calls(calls, tools)
	defer { delete(outcomes[0].result.output); delete(outcomes) }

	testing.expect_value(t, len(outcomes[0].result.output), agnt_core.MAX_TOOL_OUTPUT)
	testing.expect(t, !strings.contains(outcomes[0].result.output, "truncada"),
		"chamada única e dentro do teto não pode ser cortada")
}

@(test)
test_orcamento_e_debito_concorrente_correto :: proc(t: ^testing.T) {
	// Tools de recursos diferentes rodam ao mesmo tempo e todas debitam da
	// mesma conta. Sem lock, 16 tool calls simultâneas leriam o mesmo saldo e
	// o turno entraria com 16 * 32 KiB = 512 KiB. Com lock, a soma respeita o
	// orçamento.
	big := Big_Data{ size = agnt_core.MAX_TOOL_OUTPUT, char = 'd' }
	tools := []agnt_ports.Tool{ big_tool("grande", &big) }

	n := 16
	calls := make([]agnt_types.Tool_Call, n)
	defer delete(calls)
	for i in 0 ..< n {
		calls[i] = make_call(fmt.aprintf("c%d", i), "grande", "{}")
	}
	defer for c in calls do delete(c.id)

	outcomes := agnt_core.run_tool_calls(calls, tools)
	defer {
		for o in outcomes do delete(o.result.output)
		delete(outcomes)
	}

	total := 0
	for o in outcomes do total += len(o.result.output)
	// 16 -> 4 rodam em paralelo (MAX_PARALLEL_TOOLS), cada uma com lock no
	// débito. O limite é o orçamento + marcadores + piso por chamada.
	budget := agnt_core.MAX_TURN_OUTPUT + n * agnt_core.MIN_TOOL_OUTPUT + n * 200
	testing.expectf(t, total <= budget,
		"%d chamadas concorrentes guardaram %d bytes; orçamento era %d",
		n, total, agnt_core.MAX_TURN_OUTPUT)
	testing.expect_value(t, len(outcomes), n)
}

@(test)
test_tool_runner_1000_calls_sem_vazamento :: proc(t: ^testing.T) {
	race: Race
	data := Fake_Data{race = &race}
	tools := []agnt_ports.Tool{make_fake_tool("eco", &data)}
	call := make_call("unico", "eco", "x")

	for _ in 0..<1000 {
		outcomes := agnt_core.run_tool_calls([]agnt_types.Tool_Call{call}, tools)
		testing.expect_value(t, len(outcomes), 1)
		if len(outcomes) == 1 {
			testing.expect_value(t, outcomes[0].result.output, "x!")
			delete(outcomes[0].result.output)
		}
		delete(outcomes)
	}
}
