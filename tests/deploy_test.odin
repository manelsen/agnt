package tests

// Testes do PRD-002 / RFC-002: prazo de turno, parada limpa, diretório de
// estado explícito e trava de instância.
//
// O que NÃO dá para testar aqui, e por quê:
//  - `SIGTERM` de verdade no binário: o runner de teste roda os testes no mesmo
//    processo, e um `kill(getpid())` mataria a suíte. A prova de sinal é feita
//    executando o binário (ver docs/deploy-seguro.md, seção "Provas").
//  - `config.init()` recusando sem HOME: ele chama `os.exit(1)`, que derrubaria
//    o runner. O que é testável — `resolve_state_root` — está testado.
//
// Ver docs/PRD-002-deploy-seguro.md §4 e docs/RFC-002-deadline-e-parada-limpa.md.

import "core:testing"
import "core:os"
import "core:time"
import "core:strings"

import agnt_core "../src/agnt_core"
import config "../src/config"

// --- R1: prazo de turno ---

@(test)
test_turn_clock_comeca_aberto :: proc(t: ^testing.T) {
	clock := agnt_core.turn_clock_begin(600 * time.Second)
	expired, elapsed := agnt_core.turn_clock_expired(&clock)
	testing.expect(t, !expired, "turno recém-começado não pode estar expirado")
	testing.expect(t, elapsed < 1 * time.Second, "elapsed absurdo logo no início")
}

@(test)
test_turn_clock_expira_de_verdade :: proc(t: ^testing.T) {
	// Prazo de 50 ms: o teste mede o tempo real, não simula o relógio.
	clock := agnt_core.turn_clock_begin(50 * time.Millisecond)
	expired, _ := agnt_core.turn_clock_expired(&clock)
	testing.expect(t, !expired, "não pode expirar antes do prazo")

	time.sleep(70 * time.Millisecond)
	expired2, elapsed := agnt_core.turn_clock_expired(&clock)
	testing.expect(t, expired2, "o prazo de 50 ms devia ter estourado após 70 ms")
	testing.expect(t, elapsed >= 50 * time.Millisecond, "elapsed menor que o prazo")
}

@(test)
test_turn_clock_zero_nao_expira :: proc(t: ^testing.T) {
	// `AGNT_TURN_DEADLINE=0` é escape explícito para debug.
	clock := agnt_core.turn_clock_begin(0)
	time.sleep(20 * time.Millisecond)
	expired, elapsed := agnt_core.turn_clock_expired(&clock)
	testing.expect(t, !expired, "prazo 0 significa sem limite")
	testing.expect(t, elapsed > 0, "elapsed precisa continuar sendo medido")
}

// --- R2: shutdown idempotente e em ordem LIFO ---

shutdown_calls: [dynamic]int

hook_a :: proc() { append(&shutdown_calls, 1) }
hook_b :: proc() { append(&shutdown_calls, 2) }
hook_c :: proc() { append(&shutdown_calls, 3) }

@(test)
test_shutdown_roda_uma_vez_em_lifo :: proc(t: ^testing.T) {
	// O estado é global no pacote: este teste registra e roda. Como a suíte roda
	// os testes em ordem alfabética de nome, `test_shutdown_*` fica isolado dos
	// demais (nenhum outro registra hooks).
	shutdown_calls = make([dynamic]int)
	defer delete(shutdown_calls)

	agnt_core.shutdown_register(hook_a)
	agnt_core.shutdown_register(hook_b)
	agnt_core.shutdown_register(hook_c)

	agnt_core.shutdown_run()
	agnt_core.shutdown_run() // idempotente: não roda de novo

	testing.expect_value(t, len(shutdown_calls), 3)
	if len(shutdown_calls) == 3 {
		// LIFO: o último registrado roda primeiro (como `defer`).
		testing.expect_value(t, shutdown_calls[0], 3)
		testing.expect_value(t, shutdown_calls[1], 2)
		testing.expect_value(t, shutdown_calls[2], 1)
	}
}

@(test)
test_stop_nao_foi_pedido_no_comeco :: proc(t: ^testing.T) {
	testing.expect(t, !agnt_core.stop_requested(),
		"nenhum sinal foi enviado; a flag não pode estar ligada")
}

// --- R3: diretório de estado ---

@(test)
test_state_root_usa_home_por_padrao :: proc(t: ^testing.T) {
	// Sem AGNT_HOME, o caminho é $HOME/.agnt — o padrão histórico, preservado.
	os.unset_env("AGNT_HOME")
	home, has_home := os.lookup_env("HOME", context.temp_allocator)
	if !has_home do testing.fail_now(t, "HOME não definido no ambiente de teste")

	root, ok := config.resolve_state_root()
	defer delete(root)
	testing.expect(t, ok, "com HOME definido, o caminho precisa resolver")
	testing.expect_value(t, root, strings.concatenate({home, "/.agnt"}))
}

@(test)
test_state_root_prefere_agnt_home :: proc(t: ^testing.T) {
	// AGNT_HOME manda, inclusive sobre HOME. É o que permite rodar dois agentes
	// (ou um em container com /var/lib/agnt).
	os.set_env("AGNT_HOME", "/tmp/agnt_home_explicito/")
	defer os.unset_env("AGNT_HOME")

	root, ok := config.resolve_state_root()
	defer delete(root)
	testing.expect(t, ok)
	// A barra final do valor é removida para não gerar `//` nos caminhos.
	testing.expect_value(t, root, "/tmp/agnt_home_explicito")
}

// --- R4: trava de instância ---

@(test)
test_state_lock_bloqueia_segundo_dono :: proc(t: ^testing.T) {
	dir := "/tmp/agnt_lock_teste"
	_ = os.remove_all(dir)
	_ = os.make_directory(dir)
	defer os.remove_all(dir)

	first, ok1, _ := agnt_core.acquire_state_lock(dir)
	defer agnt_core.release_state_lock(&first)
	testing.expect(t, ok1, "a primeira trava tem que ser obtida")

	// Segundo dono: `flock` não é reentrante entre processos, mas é entre fds do
	// MESMO processo? Não — cada `flock` num fd distinto do mesmo processo
	// conflita, então dá para provar aqui sem subprocesso.
	second, ok2, owner := agnt_core.acquire_state_lock(dir)
	defer agnt_core.release_state_lock(&second)
	testing.expect(t, !ok2, "o segundo dono não pode obter a trava")
	testing.expect_value(t, owner, os.get_pid())

	// E depois de liberar, volta a ser possível.
	agnt_core.release_state_lock(&first)
	third, ok3, _ := agnt_core.acquire_state_lock(dir)
	defer agnt_core.release_state_lock(&third)
	testing.expect(t, ok3, "com a trava liberada, outro dono entra")
}

@(test)
test_state_lock_respeita_escape_explicito :: proc(t: ^testing.T) {
	dir := "/tmp/agnt_lock_escape"
	_ = os.remove_all(dir)
	_ = os.make_directory(dir)
	defer os.remove_all(dir)

	first, ok1, _ := agnt_core.acquire_state_lock(dir)
	defer agnt_core.release_state_lock(&first)
	testing.expect(t, ok1)

	os.set_env("AGNT_ALLOW_MULTI", "1")
	defer os.unset_env("AGNT_ALLOW_MULTI")

	second, ok2, _ := agnt_core.acquire_state_lock(dir)
	testing.expect(t, ok2, "AGNT_ALLOW_MULTI=1 é escape explícito e deve funcionar")
	testing.expect(t, !second.held, "no modo escape não há trava a liberar")
}

@(test)
test_state_lock_nao_quebra_em_diretorio_inexistente :: proc(t: ^testing.T) {
	// Caminho ruim não pode derrubar o agente: avisar e seguir é melhor que
	// morrer por causa de um diretório que ainda será criado.
	lock, ok, _ := agnt_core.acquire_state_lock("/tmp/agnt_lock_inexistente_xyz/sub")
	defer agnt_core.release_state_lock(&lock)
	testing.expect(t, ok, "falha em abrir a trava não pode ser fatal")
	testing.expect(t, !lock.held)
}

// --- R5: unidade systemd ---

@(test)
test_unidade_systemd_tem_parada_e_log :: proc(t: ^testing.T) {
	unit := agnt_core.service_unit_content("/usr/bin/agnt", "/home/user")
	defer delete(unit)

	// Diretivas que a RFC 002 §2.5 exige. Se alguma sumir, o `systemctl stop`
	// volta a matar no meio do turno ou o journal cresce sem limite.
	for needle in ([?]string{
		"KillSignal=SIGTERM",
		"TimeoutStopSec=90",
		"StandardOutput=journal",
		"StandardError=journal",
		"LogRateLimitIntervalSec=30s",
		"LogRateLimitBurst=1000",
		"Restart=always",
		"StartLimitBurst=5",
	}) {
		testing.expectf(t, strings.contains(unit, needle),
			"unidade sem '%s'; systemd não vai respeitar a parada limpa", needle)
	}
}
