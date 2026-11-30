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
import "core:os"
import "core:strings"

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
	defer delete(argv)

	testing.expect_value(t, argv[0], "/usr/bin/bwrap")
	testing.expect(t, contains(argv, "--unshare-all"), "sem --unshare-all não há isolamento")
	testing.expect(t, !contains(argv, "--share-net"),
		"rede tem que ficar cortada por padrão; decisão 1 da RFC 003")
	testing.expect(t, contains(argv, "--die-with-parent"),
		"sem --die-with-parent um sleep sobrevive ao systemctl stop")
	testing.expect(t, contains(argv, "--new-session"),
		"sem --new-session o TIOCSTI injeta comandos no pai")
}

@(test)
test_sandbox_argv_rede_sob_pedido :: proc(t: ^testing.T) {
	dir := "/tmp/agnt_sb_ws2"
	state := "/tmp/agnt_sb_state2"
	_ = os.make_directory(dir)
	_ = os.make_directory(state)
	defer { os.remove_all(dir); os.remove_all(state) }

	argv := agnt_tools.sandbox_build_argv(make_plan(), "curl https://exemplo", profile_para(dir, state, true))
	defer delete(argv)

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
	defer delete(argv)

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
	defer delete(argv)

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
	defer delete(argv)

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
	defer delete(argv)

	for a, i in argv {
		testing.expectf(t, len(a) > 0, "argumento vazio na posição %d do argv", i)
	}
	// O último argumento é o comando do usuário, não lixo.
	testing.expect_value(t, argv[len(argv) - 1], "echo oi")
}
