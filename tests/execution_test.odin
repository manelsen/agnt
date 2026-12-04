package tests

// Testes de `run_shell_command`: teto de tempo, morte do grupo de processos e
// diretório de trabalho.
//
// Todos executam `bash` de verdade. Os tempos são medidos, não simulados — se
// o timeout parar de funcionar, o teste trava até o runner do `odin test`
// desistir, que é exatamente o sintoma que se quer evitar em produção.
//
// Ver docs/execucao-shell.md para o antes/depois medido.

import "core:testing"
import "core:mem"
import "core:strings"
import "core:time"
import "core:fmt"
import "core:os"
import "core:sys/linux"
import agnt_tools "../src/adapters/tools"
import agnt_ports "../src/agnt_ports"

// Envolve `run_shell_command_exec` com o JSON que o modelo mandaria.
shell :: proc(command: string, timeout_seconds := 0) -> agnt_ports.Tool_Result {
	// `{{` e `}}` são o escape de chave no `fmt`; sem ele o JSON sai como
	// `%!(MISSING CLOSE BRACE)command"...` e o tool devolve erro em microssegundos.
	args := timeout_seconds > 0 \
		? fmt.aprintf(`{{"command":%q,"timeout_seconds":%d}}`, command, timeout_seconds) \
		: fmt.aprintf(`{{"command":%q}}`, command)
	defer delete(args)
	return agnt_tools.run_shell_command_exec(nil, args)
}

@(test)
test_shell_network_never_exposed :: proc(t: ^testing.T) {
	os.set_env("AGNT_SHELL_NETWORK", "1")
	defer os.unset_env("AGNT_SHELL_NETWORK")
	tools_com := agnt_tools.make_execution_tools("/tmp", "/tmp")
	defer agnt_tools.destroy_execution_tools(&tools_com)
	testing.expect(t, !strings.contains(tools_com[0].parameters_json, `"network"`),
		"rede do shell não pode ser exposta; use run_net")
}

@(test)
test_shell_rejeita_network_sem_opt_in :: proc(t: ^testing.T) {
	os.unset_env("AGNT_SHELL_NETWORK")
	defer os.unset_env("AGNT_SHELL_NETWORK")
	res := agnt_tools.run_shell_command_exec(nil, `{"command":"true","network":true}`)
	testing.expect(t, !res.success)
	testing.expect(t, strings.contains(res.error, "run_net"))
	agnt_ports.tool_result_destroy(&res)
}

@(test)
test_shell_timeout_interrompe_comando_longo :: proc(t: ^testing.T) {
	// 30 s de `sleep` com teto de 1 s: antes desta correção, o teste levaria
	// 30 s; agora tem que voltar em ~1 s e dizer que interrompeu.
	start := time.now()
	res := shell("sleep 30; echo nao-devia-chegar", 1)
	elapsed := time.since(start)
	defer delete(res.output)

	testing.expect(t, res.success, "o tool devolve sucesso com aviso, não erro")
	testing.expectf(t, elapsed < 5 * time.Second,
		"levou %v; o teto era 1 s", elapsed)
	testing.expect(t, strings.contains(res.output, "Timeout"),
		fmt.tprintf("saída sem aviso de timeout: %q", res.output))
	testing.expect(t, !strings.contains(res.output, "nao-devia-chegar"),
		"o comando continuou depois do timeout")
}

@(test)
test_shell_timeout_mata_o_grupo_inteiro :: proc(t: ^testing.T) {
	// Um filho em background com nome único. Se só o `bash` for morto, o
	// `sleep` fica órfão rodando.
	marca := fmt.aprintf("agnt_orfao_%d", time.now()._nsec)
	defer delete(marca)

	start := time.now()
	comando := fmt.aprintf("sleep 300; echo %s", marca)
	defer delete(comando)
	res := shell(comando, 1)
	elapsed := time.since(start)
	defer delete(res.output)

	testing.expectf(t, elapsed < 5 * time.Second, "levou %v", elapsed)

	// Nenhum `sleep 300` pode ter sobrado.
	//
	// O padrão precisa ser ancorado em `^...$`: o comando de verificação roda
	// dentro de um `bash -c "<este texto>"`, então um `pgrep -f 'sleep 300'`
	// solto casa com o próprio `pgrep` e com o wrapper, e o teste acusa órfão
	// que não existe (foi o que aconteceu na primeira execução).
	//
	// O laço dá 2 s de folga: o SIGKILL é imediato, mas o kernel pode levar um
	// instante para recolher o processo e o `/proc` ainda listá-lo.
	restantes := ""
	for _ in 0 ..< 20 {
		check := shell("pgrep -f '^sleep 300$' | wc -l", 5)
		restantes = strings.trim_space(check.output)
		delete(check.output)
		if restantes == "0" {
			break
		}
		time.sleep(100 * time.Millisecond)
	}
	testing.expectf(t, restantes == "0",
		"sobrou processo do comando morto: %q", restantes)
}

@(test)
test_shell_respeita_workspace :: proc(t: ^testing.T) {
	// Antes: `pwd` devolvia o cwd do agente (frequentemente `/`).
	dir := "/tmp/agnt_shell_cwd_teste"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	if err := os.make_directory(dir); err != nil {
		testing.expectf(t, false, "não criou %s: %v", dir, err)
		return
	}

	data := new(agnt_tools.Workspace_Tool_Data)
	defer free(data)
	data.workspace_path = dir
	// Sandbox desligado explicitamente: este teste é sobre `cwd`, e sem `bwrap`
	// no ambiente um plano `auto` recusaria o comando (que é o comportamento
	// certo — ver tests/sandbox_test.odin). Aqui, roda cru.
	data.sandbox = agnt_tools.Sandbox_Plan{ mode = .Off }

	res := agnt_tools.run_shell_command_exec(data, `{"command":"pwd"}`)
	defer delete(res.output)

	testing.expect_value(t, strings.trim_space(res.output), dir)
}

@(test)
test_shell_sem_timeout_usa_o_padrao :: proc(t: ^testing.T) {
	// O padrão é 60 s: um comando curto tem que terminar normalmente, sem
	// aviso de timeout.
	res := shell("echo ok")
	defer delete(res.output)

	testing.expect(t, res.success)
	testing.expect_value(t, strings.trim_space(res.output), "ok")
}

@(test)
test_shell_capta_stdout_e_stderr_juntos :: proc(t: ^testing.T) {
	// O pipe é compartilhado de propósito: o usuário vê a ordem real.
	res := shell("echo saida; echo erro >&2")
	defer delete(res.output)

	testing.expect(t, res.success)
	testing.expect(t, strings.contains(res.output, "saida"))
	testing.expect(t, strings.contains(res.output, "erro"))
}

@(test)
test_shell_exit_code_aparece :: proc(t: ^testing.T) {
	res := shell("exit 3")
	defer delete(res.output)

	testing.expect(t, strings.contains(res.output, "Exit Code: 3"))
}

@(test)
test_shell_comando_vazio_e_recusado :: proc(t: ^testing.T) {
	res := shell("   ")
	defer {
		delete(res.output)
		delete(res.error)
	}

	testing.expect(t, !res.success)
}

// --- Ownership do argv de execução ---
//
// O `run_shell_command` monta um argv prefixado por `prlimit` e libera só o
// array, não cada elemento. O teste força o caminho de argv sem executar nada
// de fato: o `prlimit` apontado não existe, então o spawn falha antes de
// qualquer fork, mas depois que o argv foi montado.
//
// Rode também com `-sanitize:address`: o argv passado ao `process_start` não
// pode apontar para elementos de `limits_argv` já liberados.
@(test)
test_shell_libera_argv_e_args_quando_spawn_falha :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig

	// `prlimit` é do plano (dono: `destroy_execution_tools`); aqui o teste é o
	// dono, e a função não pode liberá-lo.
	prlimit := strings.clone("/agnt/nao_existe_prlimit_xyz")
	data := agnt_tools.Workspace_Tool_Data {
		sandbox = agnt_tools.Sandbox_Plan {
			mode          = .Off,
			prlimit       = prlimit,
			prlimit_found = true,
		},
		limits = agnt_tools.Resource_Limits{ cpu_secs = 60 },
	}

	res := agnt_tools.run_shell_command_exec(&data, `{"command":"true"}`)
	testing.expect(t, !res.success, "prlimit inexistente tem que falhar no spawn")
	agnt_ports.tool_result_destroy(&res)
	delete(prlimit)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// --- Destruição única das tools de execução ---
//
// `delegate_task` registrava `destroy_execution_tools(exec_tools)` e também
// `delete(exec_tools)`; o `delete` rodava primeiro e o destrutor lia o array
// liberado. O contrato novo: o destrutor recebe o array, libera o `data`
// compartilhado e o próprio array, e o chamador registra UM defer só.
@(test)
test_exec_tools_destroy_unico :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig

	exec_tools := agnt_tools.make_execution_tools("/tmp/agnt_exec_destroy_ws", "/tmp/agnt_exec_destroy_state")
	testing.expect(t, len(exec_tools) > 0)

	agnt_tools.destroy_execution_tools(&exec_tools)
	testing.expect_value(t, len(exec_tools), 0)

	// Idempotente: um segundo destroy não pode tocar memória já liberada.
	agnt_tools.destroy_execution_tools(&exec_tools)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// --- Destruição das tools de delegação ---
@(test)
test_delegation_tools_destroy_unico :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig

	delegate_tools := agnt_tools.make_delegation_tools(
		"http://127.0.0.1:1/v1/chat/completions",
		"chave",
		"modelo",
		"/tmp/agnt_delegate_ws",
		"/tmp/agnt_delegate_state",
	)
	testing.expect(t, len(delegate_tools) > 0)

	agnt_tools.destroy_delegation_tools(&delegate_tools)
	testing.expect_value(t, len(delegate_tools), 0)
	agnt_tools.destroy_delegation_tools(&delegate_tools)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_shell_nao_herda_ambiente_do_host :: proc(t: ^testing.T) {
	dir := "/tmp/agnt_shell_env_test"
	_ = os.make_directory(dir)
	defer os.remove_all(dir)

	os.set_env("SSH_CONNECTION", "203.0.113.10 12345 198.51.100.20 22")
	os.set_env("PI_SESSION_FILE", "/tmp/sessao-do-operador.jsonl")
	os.set_env("CLAUDECODE", "1")
	defer {
		os.unset_env("SSH_CONNECTION")
		os.unset_env("PI_SESSION_FILE")
		os.unset_env("CLAUDECODE")
	}

	// `shell()` roda com self=nil (sem sandbox). Este teste precisa do plano
	// real do tool para provar o `--clearenv`.
	tools := agnt_tools.make_execution_tools(dir, "")
	defer agnt_tools.destroy_execution_tools(&tools)
	data := cast(^agnt_tools.Workspace_Tool_Data)tools[0].data

	res := agnt_tools.run_shell_command_exec(data, `{"command":"env | grep -E '^(SSH_CONNECTION|PI_SESSION_FILE|CLAUDECODE)=' || true"}`)
	defer {
		delete(res.output)
		if len(res.error) > 0 do delete(res.error)
	}
	testing.expect(t, res.success, "o shell precisa executar para o teste medir o ambiente")
	testing.expect(t, !strings.contains(res.output, "SSH_CONNECTION"),
		"SSH_CONNECTION do operador não pode chegar ao shell")
	testing.expect(t, !strings.contains(res.output, "PI_SESSION_FILE"),
		"PI_SESSION_FILE do harness não pode chegar ao shell")
	testing.expect(t, !strings.contains(res.output, "CLAUDECODE"),
		"CLAUDECODE do harness não pode chegar ao shell")
}
