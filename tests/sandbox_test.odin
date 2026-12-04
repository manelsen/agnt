package tests

// Testes do PRD-003 / RFC-003: sandbox do `run_shell_command`.
//
// O que dá para provar aqui e o que não dá:
//  - `bwrap` NÃO está instalado neste ambiente (e `apt` está bloqueado), então
//    nada aqui executa um sandbox de verdade. O que é provado é o **argv**
//    (dado puro) e as **decisões de modo** — que é onde os erros moram.
//  - O roteiro para provar o perfil num sistema com `bwrap` real está em
//    docs/sandbox-shell.md.
//
// Ver docs/RFC-003-sandbox-do-shell.md §5.

import "core:testing"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"

import agnt_util "../src/agnt_util"
import agnt_tools "../src/adapters/tools"

// --- R1: modo por variável de ambiente ---

@(test)
test_sandbox_mode_padrao_e_auto :: proc(t: ^testing.T) {
	os.unset_env("AGNT_SHELL_SANDBOX")
	testing.expect_value(t, agnt_tools.sandbox_mode_from_env(), agnt_tools.Sandbox_Mode.Auto)
}

@(test)
test_sandbox_mode_le_os_tres_valores :: proc(t: ^testing.T) {
	os.set_env("AGNT_SHELL_SANDBOX", "off")
	testing.expect_value(t, agnt_tools.sandbox_mode_from_env(), agnt_tools.Sandbox_Mode.Off)

	os.set_env("AGNT_SHELL_SANDBOX", "required")
	testing.expect_value(t, agnt_tools.sandbox_mode_from_env(), agnt_tools.Sandbox_Mode.Required)

	os.set_env("AGNT_SHELL_SANDBOX", "auto")
	testing.expect_value(t, agnt_tools.sandbox_mode_from_env(), agnt_tools.Sandbox_Mode.Auto)

	defer os.unset_env("AGNT_SHELL_SANDBOX")
}

@(test)
test_sandbox_mode_valor_lixo_cai_em_auto :: proc(t: ^testing.T) {
	// Errar para o lado de ter sandbox é a escolha: um typo em "off" não pode
	// desligar o isolamento em silêncio.
	os.set_env("AGNT_SHELL_SANDBOX", "desligado-por-favor")
	defer os.unset_env("AGNT_SHELL_SANDBOX")
	testing.expect_value(t, agnt_tools.sandbox_mode_from_env(), agnt_tools.Sandbox_Mode.Auto)
}

// --- R2: o perfil de mounts, como dado puro ---

make_plan :: proc() -> agnt_tools.Sandbox_Plan {
	// Plano "disponível" fabricado: o teste do argv não depende de bwrap estar
	// instalado, e é exatamente isso que permite testar aqui.
	return agnt_tools.Sandbox_Plan {
		mode      = .Auto,
		bwrap     = "/usr/bin/bwrap",
		available = true,
	}
}

profile_para :: proc(ws: string, state: string, net := false) -> agnt_tools.Sandbox_Profile {
	return agnt_tools.Sandbox_Profile {
		workspace  = ws,
		state_root = state,
		network    = net,
		host_dirs  = agnt_tools.DEFAULT_HOST_DIRS[:],
	}
}

contains_pair :: proc(argv: []string, a: string, b: string) -> bool {
	for i in 0 ..< len(argv) - 1 {
		if argv[i] == a && argv[i + 1] == b do return true
	}
	return false
}

contains :: proc(argv: []string, needle: string) -> bool {
	for a in argv {
		if a == needle do return true
	}
	return false
}

@(test)
test_sandbox_argv_corta_rede_por_padrao :: proc(t: ^testing.T) {
	dir := "/tmp/agnt_sb_ws1"
	state := "/tmp/agnt_sb_state1"
	_ = os.make_directory(dir)
	_ = os.make_directory(state)
	defer { os.remove_all(dir); os.remove_all(state) }

	argv := agnt_tools.sandbox_build_argv(make_plan(), "echo oi", profile_para(dir, state))
	defer agnt_util.strings_slice_destroy(argv)

	testing.expect_value(t, argv[0], "/usr/bin/bwrap")
	testing.expect(t, contains(argv, "--unshare-all"), "sem --unshare-all não há isolamento")
	testing.expect(t, !contains(argv, "--share-net"),
		"rede tem que ficar cortada por padrão; decisão 1 da RFC 003")
	testing.expect(t, contains(argv, "--die-with-parent"),
		"sem --die-with-parent um sleep sobrevive ao systemctl stop")
	testing.expect(t, contains(argv, "--new-session"),
		"sem --new-session o TIOCSTI injeta comandos no pai")
	testing.expect(t, contains(argv, "--clearenv"),
		"sem --clearenv o sandbox herda SSH_CONNECTION e o ambiente do operador")
}

@(test)
test_sandbox_argv_rede_sob_pedido :: proc(t: ^testing.T) {
	dir := "/tmp/agnt_sb_ws2"
	state := "/tmp/agnt_sb_state2"
	_ = os.make_directory(dir)
	_ = os.make_directory(state)
	defer { os.remove_all(dir); os.remove_all(state) }

	argv := agnt_tools.sandbox_build_argv(make_plan(), "curl https://exemplo", profile_para(dir, state, true))
	defer agnt_util.strings_slice_destroy(argv)

	testing.expect(t, contains(argv, "--share-net"), "network=true precisa liberar a rede")
}

@(test)
test_sandbox_argv_monta_workspace_rw_e_estado_ro :: proc(t: ^testing.T) {
	dir := "/tmp/agnt_sb_ws3"
	state := "/tmp/agnt_sb_state3"
	_ = os.make_directory(dir)
	_ = os.make_directory(state)
	defer { os.remove_all(dir); os.remove_all(state) }

	argv := agnt_tools.sandbox_build_argv(make_plan(), "ls", profile_para(dir, state))
	defer agnt_util.strings_slice_destroy(argv)

	// O workspace é o ÚNICO caminho gravável.
	testing.expect(t, contains_pair(argv, "--bind", dir), "workspace precisa ser --bind (rw)")
	testing.expect(t, contains_pair(argv, "--ro-bind", state),
		"diretório de estado tem que ser somente-leitura: é onde mora a API key")
	testing.expect(t, contains(argv, "/workspace"), "workspace monta em /workspace")
	testing.expect(t, contains(argv, "/agnt"), "estado monta em /agnt")

	// HOME dentro do sandbox = /workspace: ferramenta que escreve em $HOME não
	// escapa para a home real.
	testing.expect(t, contains_pair(argv, "--setenv", "HOME"))
	for i in 0 ..< len(argv) - 1 {
		if argv[i] == "--setenv" && argv[i + 1] == "HOME" {
			testing.expect_value(t, argv[i + 2], "/workspace")
		}
	}

	// O comando do usuário vem depois de `--`, sem passar por interpolação.
	sep := -1
	for a, i in argv {
		if a == "--" { sep = i; break }
	}
	testing.expect(t, sep > 0, "argv sem `--` deixa o comando ser interpretado como opção")
	if sep > 0 {
		testing.expect_value(t, argv[sep + 1], "bash")
		testing.expect_value(t, argv[sep + 2], "-c")
		testing.expect_value(t, argv[sep + 3], "ls")
	}
}

@(test)
test_sandbox_argv_tmp_privado_e_estado_do_workspace_ro :: proc(t: ^testing.T) {
	dir := "/tmp/agnt_sb_ws_tmp"
	_ = os.make_directory(dir)
	defer os.remove_all(dir)

	for name in ([?]string{"memory.db", "telegram_offset"}) {
		path, _ := filepath.join({dir, name})
		_ = os.write_entire_file_from_string(path, "x")
		delete(path)
	}

	argv := agnt_tools.sandbox_build_argv(make_plan(), "ls /tmp", profile_para(dir, ""))
	defer agnt_util.strings_slice_destroy(argv)

	testing.expect(t, contains_pair(argv, "--tmpfs", "/tmp"), "sem /tmp privado o shell fica sem tmp")
	testing.expect(t, contains_pair(argv, "--setenv", "TMPDIR"), "TMPDIR precisa apontar para o tmp privado")
	testing.expect(t, contains_pair(argv, "--ro-bind", "/tmp/agnt_sb_ws_tmp/memory.db"),
		"memory.db não pode ser reescrita pelo shell")
	testing.expect(t, contains(argv, "/workspace/memory.db"), "memory.db precisa ser mascarada no destino")
	testing.expect(t, contains_pair(argv, "--ro-bind", "/tmp/agnt_sb_ws_tmp/telegram_offset"),
		"telegram_offset não pode ser reescrito pelo shell")
}

@(test)
test_sandbox_argv_nao_monta_diretorio_inexistente :: proc(t: ^testing.T) {
	// /lib64 não existe em Alpine nem em sistemas 32-bit; `--ro-bind` num
	// caminho inexistente faz o bwrap falhar com erro obscuro.
	dir := "/tmp/agnt_sb_ws4"
	_ = os.make_directory(dir)
	defer os.remove_all(dir)

	profile := agnt_tools.Sandbox_Profile {
		workspace  = dir,
		state_root = "",
		// Um caminho que quase certamente não existe.
		host_dirs  = []string{ "/usr", "/nao_existe_agnt_xyz" },
	}
	argv := agnt_tools.sandbox_build_argv(make_plan(), "true", profile)
	defer agnt_util.strings_slice_destroy(argv)

	testing.expect(t, contains(argv, "/usr"))
	testing.expect(t, !contains(argv, "/nao_existe_agnt_xyz"),
		"caminho inexistente não pode entrar no argv")
}

@(test)
test_sandbox_argv_omite_estado_quando_dentro_do_workspace :: proc(t: ^testing.T) {
	// Se o estado fica DENTRO do workspace (configuração incomum mas válida),
	// montá-lo duas vezes com regras opostas é conflito. A regra: workspace
	// ganha, e /agnt não é montado.
	root := "/tmp/agnt_sb_prev"
	dir := "/tmp/agnt_sb_prev/workspace"
	_ = os.make_directory_all(dir)
	defer os.remove_all(root)

	argv := agnt_tools.sandbox_build_argv(make_plan(), "true", profile_para(dir, root))
	defer agnt_util.strings_slice_destroy(argv)

	testing.expect(t, !contains_pair(argv, "--ro-bind", root),
		"estado dentro do workspace não pode ser montado ro por cima do bind rw")
}

// --- R3: recusa acionável ---

@(test)
test_sandbox_recusa_diz_o_que_fazer :: proc(t: ^testing.T) {
	plan := agnt_tools.Sandbox_Plan {
		mode      = .Auto,
		available = false,
		reason    = "bwrap não encontrado no PATH",
	}
	msg := agnt_tools.sandbox_refusal_message(plan)
	defer delete(msg)

	testing.expect(t, strings.contains(msg, "bwrap não encontrado"), "a mensagem tem que dizer a causa")
	testing.expect(t, strings.contains(msg, "AGNT_SHELL_SANDBOX=off"),
		"a mensagem tem que dizer a saída, senão vira beco sem saída")
	testing.expect(t, strings.contains(msg, "recusado"), "o modelo precisa saber que não rodou")
}

@(test)
test_sandbox_modo_required_nao_oferece_escape :: proc(t: ^testing.T) {
	// `required` é escolha de quem administra: sugerir `off` seria contradizer
	// a configuração.
	plan := agnt_tools.Sandbox_Plan {
		mode      = .Required,
		available = false,
		reason    = "bwrap não encontrado no PATH",
	}
	msg := agnt_tools.sandbox_refusal_message(plan)
	defer delete(msg)

	testing.expect(t, strings.contains(msg, "required"))
	testing.expect(t, !strings.contains(msg, "AGNT_SHELL_SANDBOX=off"),
		"modo required não pode sugerir desligar o sandbox")
}

@(test)
test_sandbox_modo_off_nao_tem_mensagem_de_recusa :: proc(t: ^testing.T) {
	plan := agnt_tools.Sandbox_Plan{ mode = .Off }
	msg := agnt_tools.sandbox_refusal_message(plan)
	defer delete(msg)
	testing.expect_value(t, msg, "")
}

@(test)
test_sandbox_argv_nao_tem_argumento_vazio :: proc(t: ^testing.T) {
	// Um slot a mais em `make([]string, len(inner) + 2)` virava argumento VAZIO
	// no fim do argv. O bwrap recebia isso como um argumento posicional extra.
	// O teste do argv puro não pegaria (o vazio nasce na montagem, não no
	// construtor), então o caso é checado aqui sobre a lista que o construtor
	// devolve — e a montagem ficou sem `+2` por causa disto.
	dir := "/tmp/agnt_sb_ws5"
	_ = os.make_directory(dir)
	defer os.remove_all(dir)

	argv := agnt_tools.sandbox_build_argv(make_plan(), "echo oi", profile_para(dir, ""))
	defer agnt_util.strings_slice_destroy(argv)

	for a, i in argv {
		testing.expectf(t, len(a) > 0, "argumento vazio na posição %d do argv", i)
	}
	// O último argumento é o comando do usuário, não lixo.
	testing.expect_value(t, argv[len(argv) - 1], "echo oi")
}

// --- Tetos de recurso por comando (degrau 1,5) ---
//
// Contexto medido neste ambiente: criar cgroup exige root (`mkdir
// /sys/fs/cgroup/x` → EACCES, `systemd-run --user` → "Failed to connect to
// bus"). `prlimit` faz o mesmo por processo sem privilégio nenhum. A decisão
// está em docs/vm-por-usuario.md.
//
// O argv é provado como dado puro; um teste abaixo executa `prlimit` de
// verdade, porque um prefixo bem montado que não limita nada seria pior que
// nenhum prefixo.

plan_com_prlimit :: proc() -> agnt_tools.Sandbox_Plan {
	p := make_plan()
	p.prlimit = "/usr/bin/prlimit"
	p.prlimit_found = true
	return p
}

profile_com_limites :: proc(ws, state: string, mem_mb, cpu_secs: int) -> agnt_tools.Sandbox_Profile {
	p := profile_para(ws, state)
	p.limits = agnt_tools.Resource_Limits{ memory_mb = mem_mb, cpu_secs = cpu_secs }
	return p
}

@(test)
test_limites_argv_tem_teto_de_memoria_e_cpu :: proc(t: ^testing.T) {
	argv := agnt_tools.sandbox_limits_argv(plan_com_prlimit(), {memory_mb = 512, cpu_secs = 60})
	defer agnt_util.strings_slice_destroy(argv)

	testing.expect_value(t, len(argv), 5)
	testing.expect_value(t, argv[0], "/usr/bin/prlimit")
	// Bytes, não `512M`: o `prlimit` do util-linux 2.38 lê `--as=512M` como 512
	// bytes e o processo morre no carregamento. Ver o comentário em sandbox.odin.
	testing.expect_value(t, argv[1], "--as=536870912")
	testing.expect_value(t, argv[2], "--data=536870912")
	testing.expect_value(t, argv[3], "--cpu=60")
	testing.expect_value(t, argv[4], "--")
}

@(test)
test_limites_argv_sem_memoria_omite_as_e_data :: proc(t: ^testing.T) {
	// `0` significa "sem teto", não "teto de zero byte" — que mataria qualquer
	// comando na primeira alocação.
	argv := agnt_tools.sandbox_limits_argv(plan_com_prlimit(), {memory_mb = 0, cpu_secs = 30})
	defer agnt_util.strings_slice_destroy(argv)

	testing.expect_value(t, len(argv), 3)
	testing.expect_value(t, argv[0], "/usr/bin/prlimit")
	testing.expect_value(t, argv[1], "--cpu=30")
	testing.expect_value(t, argv[2], "--")
}

@(test)
test_limites_argv_vazio_sem_prlimit :: proc(t: ^testing.T) {
	// Sem `prlimit` no PATH a lista é vazia: o comando roda sem teto, e o boot
	// já avisou. Fingir limite aqui seria pior que não ter.
	p := make_plan()
	p.prlimit_found = false
	argv := agnt_tools.sandbox_limits_argv(p, {memory_mb = 512, cpu_secs = 60})
	testing.expect_value(t, len(argv), 0)
}

@(test)
test_limites_argv_vazio_sem_teto_configurado :: proc(t: ^testing.T) {
	argv := agnt_tools.sandbox_limits_argv(plan_com_prlimit(), {memory_mb = 0, cpu_secs = 0})
	testing.expect_value(t, len(argv), 0)
}

@(test)
test_limites_prefixo_entra_no_argv_do_sandbox :: proc(t: ^testing.T) {
	dir := "/tmp/agnt_sb_lim"
	_ = os.make_directory(dir)
	defer os.remove_all(dir)

	argv := agnt_tools.sandbox_build_argv(
		plan_com_prlimit(),
		"echo oi",
		profile_com_limites(dir, "", 256, 10),
	)
	defer agnt_util.strings_slice_destroy(argv)

	// prlimit vem ANTES do bwrap: o limite vale para o sandbox inteiro,
	// incluindo o próprio bwrap.
	testing.expect_value(t, argv[0], "/usr/bin/prlimit")
	testing.expect_value(t, argv[1], "--as=268435456")
	testing.expect_value(t, argv[2], "--data=268435456")
	testing.expect_value(t, argv[3], "--cpu=10")
	testing.expect_value(t, argv[4], "--")
	testing.expect_value(t, argv[5], "/usr/bin/bwrap")
}

@(test)
test_limites_lidos_do_ambiente :: proc(t: ^testing.T) {
	// `parse_positive_int` é o que separa "300" de "abc" e de "-5": um valor
	// ruim não pode virar teto zero nem derrubar o comando.
	table := []struct {
		raw:      string,
		esperado: int,
		ok:       bool,
	}{
		{"512", 512, true},
		{"  60  ", 60, true},
		{"0", 0, false},
		{"-5", 0, false},
		{"abc", 0, false},
		{"", 0, false},
		{"12x", 0, false},
		{"999999999999", 0, false},
	}
	for caso in table {
		v, ok := agnt_tools.parse_positive_int(caso.raw)
		testing.expectf(t, ok == caso.ok, "parse_positive_int(%q) ok: obtive %v", caso.raw, ok)
		if caso.ok {
			testing.expectf(t, v == caso.esperado, "parse_positive_int(%q): obtive %d", caso.raw, v)
		}
	}
}

@(test)
test_limites_prlimit_limita_de_verdade :: proc(t: ^testing.T) {
	// O teste que importa: um argv bem formado que não limita nada seria pior
	// que nenhum limite, porque dá falsa segurança.
	//
	// Prova: sob `--as=64M`, alocar 100 MB falha. Sem o prefixo, o mesmo
	// programa aloca. As duas metades são testadas — o negativo é o que prova
	// que a falha vem do limite, não de falta de memória da máquina.
	prlimit, achou := agnt_tools.find_in_path("prlimit")
	if !achou {
		testing.expect(t, true, "prlimit ausente: nada a provar aqui")
		return
	}
	defer delete(prlimit)

	programa := `import sys
try:
    b = bytearray(100*1024*1024)
    print("alocou")
except MemoryError:
    print("MemoryError")
    sys.exit(7)
`

	// Com limite: exit 7.
	{
		argv := []string{
			prlimit, "--as=67108864", "--data=67108864", "--",
			"python3", "-c", programa,
		}
		desc := os.Process_Desc{ command = argv, stdout = os.stdout, stderr = os.stderr }
		// `os.process_start` + wait: o exit code é o sinal.
		p, err := os.process_start(desc)
		testing.expect(t, err == nil, "processo com prlimit deveria iniciar")
		if err == nil {
			state, werr := os.process_wait(p)
			testing.expect(t, werr == nil, "wait deveria funcionar")
			if werr == nil {
				testing.expectf(t, state.exit_code == 7,
					"limite de 64MiB deveria dar MemoryError (exit 7); exit obtido: %d", state.exit_code)
			}
		}
	}

	// Sem limite: aloca (exit 0). Prova que o exit 7 acima veio do prlimit.
	{
		argv := []string{"python3", "-c", programa}
		desc := os.Process_Desc{ command = argv, stdout = os.stdout, stderr = os.stderr }
		p, err := os.process_start(desc)
		testing.expect(t, err == nil, "processo sem prlimit deveria iniciar")
		if err == nil {
			state, werr := os.process_wait(p)
			testing.expect(t, werr == nil, "wait deveria funcionar")
			if werr == nil {
				testing.expectf(t, state.exit_code == 0,
					"sem limite o programa deveria alocar e sair 0; exit obtido: %d", state.exit_code)
			}
		}
	}
}

// --- Ownership do argv do sandbox ---
//
// `sandbox_limits_argv` e `sandbox_build_argv` devolvem uma lista cujos
// elementos precisam pertencer ao chamador: o `strings_slice_destroy` libera
// cada string e depois o array. Enquanto os literais do plano forem devolvidos
// por empréstimo, o destroy acusa bad free.
@(test)
test_sandbox_argv_elementos_pertencem_ao_chamador :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig

	plan := make_plan() // literais fabricados: o destroy não pode tocá-los
	profile := profile_para("/tmp/agnt_sb_mem_ws", "/tmp/agnt_sb_mem_state")
	argv := agnt_tools.sandbox_build_argv(plan, "echo oi", profile)
	testing.expect(t, len(argv) > 0)
	agnt_util.strings_slice_destroy(argv)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_sandbox_limites_argv_elementos_pertencem_ao_chamador :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig

	argv := agnt_tools.sandbox_limits_argv(plan_com_prlimit(), {memory_mb = 512, cpu_secs = 60})
	testing.expect_value(t, len(argv), 5)
	agnt_util.strings_slice_destroy(argv)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.bad_free_array), 0)
}
