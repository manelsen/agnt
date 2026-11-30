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
	res := shell(fmt.aprintf("sleep 300; echo %s", marca), 1)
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
	defer delete(res.output)

	testing.expect(t, !res.success)
}
