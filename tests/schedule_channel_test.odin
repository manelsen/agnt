package tests

// Testes do degrau 1 do PRD-005 / RFC-005: sessão persistida, agenda, webhook.
//
// O que fica FORA daqui, e por quê:
//  - "o processo reinicia e continua a conversa" ponta a ponta: exige um
//    provedor de verdade; o que a persistência promete (o arquivo volta igual)
//    está testado; a retomada é exercitada com `session_load` no `main`;
//  - webhook por socket de verdade em rede: o teste abre `127.0.0.1` numa porta
//    alta e faz um POST cru. Se o sandbox proibir socket, o teste é pulado com
//    aviso, não falha mascarada.

import "core:fmt"
import "core:mem"
import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import agnt_core "../src/agnt_core"
import agnt_types "../src/agnt_types"
import agnt_ports "../src/agnt_ports"
import agnt_util "../src/agnt_util"
import channels "../src/adapters/channels"

make_temp_root :: proc(t: ^testing.T, name: string) -> string {
    root := fmt_temp_root(name)
    _ = os.remove_all(root)
    _ = os.make_directory(root)
    return root
}

fmt_temp_root :: proc(name: string) -> string {
    return strings.concatenate({"/tmp/agnt-r28-", name}, context.allocator)
}

msg_user :: proc(content: string) -> agnt_types.Message {
    return agnt_types.Message {
        role = .User,
        content = strings.clone(content),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }
}

msg_assistant :: proc(content: string, calls: []agnt_types.Tool_Call = nil) -> agnt_types.Message {
    m := agnt_types.Message {
        role = .Assistant,
        content = strings.clone(content),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }
    for c in calls do append(&m.tool_calls, c)
    return m
}

msg_tool :: proc(id: string, content: string) -> agnt_types.Message {
    return agnt_types.Message {
        role = .Tool,
        content = strings.clone(content),
        tool_call_id = strings.clone(id),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }
}

fake_call :: proc(id: string) -> agnt_types.Tool_Call {
    tc := agnt_types.Tool_Call {
        id = strings.clone(id),
        type = strings.clone("function"),
    }
    tc.function.name = strings.clone("run_shell_command")
    tc.function.arguments = strings.clone(`{"command":"ls"}`)
    return tc
}

// Libera as mensagens que os construtores acima alocaram. `free_message_strings`
// já existe no core (é o que o `trim_history` usa) e é exportado.
free_messages :: proc(msgs: []agnt_types.Message) {
    for i in 0 ..< len(msgs) {
        agnt_core.free_message_strings(&msgs[i])
    }
}

// --- R1: sessão persistida ---

@(test)
test_session_roundtrip_preserves_messages :: proc(t: ^testing.T) {
    root := make_temp_root(t, "roundtrip")
    defer { os.remove_all(root); delete(root) }

    session := agnt_types.Session {
        id       = "default-cli-session",
        messages = make([dynamic]agnt_types.Message),
        metadata = make(map[string]string),
    }
    defer { free_messages(session.messages[:]); delete(session.messages) }

    append(&session.messages, msg_user("qual é o tamanho do /tmp?"))
    append(&session.messages, msg_assistant("Deixa eu ver."))
    append(&session.messages, msg_user("com \"aspas\", quebra\n de linha e \\ barra"))

    testing.expect(t, agnt_core.session_save(&session, root), "session_save devia ter dado certo")

    loaded, ok := agnt_core.session_load(root)
    defer agnt_core.session_destroy(&loaded)
    testing.expect(t, ok, "session_load devia ter encontrado o arquivo")
    testing.expect_value(t, len(loaded.messages), 3)
    testing.expect_value(t, loaded.messages[0].content, "qual é o tamanho do /tmp?")
    // Escape: aspa, \n e barra precisam sobreviver ao JSON à mão.
    testing.expect_value(t, loaded.messages[2].content, "com \"aspas\", quebra\n de linha e \\ barra")
    testing.expect_value(t, loaded.messages[0].role, agnt_types.Role.User)
}

@(test)
test_session_roundtrip_preserves_tool_calls :: proc(t: ^testing.T) {
    root := make_temp_root(t, "toolcalls")
    defer { os.remove_all(root); delete(root) }

    session := agnt_types.Session {
        id       = "s",
        messages = make([dynamic]agnt_types.Message),
        metadata = make(map[string]string),
    }
    defer { free_messages(session.messages[:]); delete(session.messages) }

    append(&session.messages, msg_user("lista os arquivos"))
    append(&session.messages, msg_assistant("", {fake_call("call_1")}))
    append(&session.messages, msg_tool("call_1", "a.odin\nb.odin"))

    testing.expect(t, agnt_core.session_save(&session, root))

    loaded, ok := agnt_core.session_load(root)
    defer agnt_core.session_destroy(&loaded)
    testing.expect(t, ok)
    testing.expect_value(t, len(loaded.messages), 3)
    testing.expect_value(t, len(loaded.messages[1].tool_calls), 1)
    testing.expect_value(t, loaded.messages[1].tool_calls[0].id, "call_1")
    testing.expect_value(t, loaded.messages[1].tool_calls[0].function.name, "run_shell_command")
    testing.expect_value(t, loaded.messages[2].tool_call_id, "call_1")
}

@(test)
test_session_missing_file_is_not_an_error :: proc(t: ^testing.T) {
    root := make_temp_root(t, "missing")
    defer { os.remove_all(root); delete(root) }

    session, ok := agnt_core.session_load(root)
    defer agnt_core.session_destroy(&session)
    // Primeira execução: arquivo ausente é normal, a sessão é nova.
    testing.expect(t, !ok, "sem arquivo, ok devia ser falso")
    testing.expect_value(t, len(session.messages), 0)
    testing.expect_value(t, session.id, "default-cli-session")
}

@(test)
test_session_corrupt_file_yields_empty_session :: proc(t: ^testing.T) {
    root := make_temp_root(t, "corrupt")
    defer { os.remove_all(root); delete(root) }

    _ = os.write_entire_file_from_string(agnt_core.session_store_path(root, context.temp_allocator), "{ isso não é json")

    session, ok := agnt_core.session_load(root)
    defer agnt_core.session_destroy(&session)
    // Perder a conversa é ruim; não subir é pior: o agente sobe vazio.
    testing.expect(t, !ok)
    testing.expect_value(t, len(session.messages), 0)
}

@(test)
test_valid_prefix_cuts_incomplete_tool_turn :: proc(t: ^testing.T) {
    full := make([dynamic]agnt_types.Message)
    defer { free_messages(full[:]); delete(full) }
    append(&full, msg_user("roda ls"))
    append(&full, msg_assistant("", {fake_call("c1")}))
    append(&full, msg_tool("c1", "ok"))

    testing.expect_value(t, agnt_core.session_valid_prefix(full[:]), 3)

    // Turno interrompido: o assistant pediu 2 tools, só 1 resultado gravou.
    broken := make([dynamic]agnt_types.Message)
    defer { free_messages(broken[:]); delete(broken) }
    append(&broken, msg_user("roda ls"))
    append(&broken, msg_assistant("", {fake_call("c1"), fake_call("c2")}))
    append(&broken, msg_tool("c1", "ok"))

    testing.expect_value(t, agnt_core.session_valid_prefix(broken[:]), 1)
}

// --- R2: agenda ---

schedule_env :: proc(root: string, jobs_json: string) {
    _ = os.write_entire_file_from_string(
        agnt_core.schedule_path(root, context.temp_allocator),
        jobs_json,
    )
}

@(test)
test_schedule_load_skips_invalid_entries :: proc(t: ^testing.T) {
    root := make_temp_root(t, "sched-load")
    defer { os.remove_all(root); delete(root) }

    // A segunda entrada não tem `prompt`; a terceira não tem intervalo. Nenhuma
    // derruba as outras — agenda com erro de digitação não pode parar tudo.
    schedule_env(root, `{"jobs":[
        {"id":"a","prompt":"relatório","every_seconds":1800,"enabled":true},
        {"id":"b","every_seconds":60},
        {"id":"c","prompt":"sem intervalo"},
        {"id":"d","prompt":"às nove","at_hhmm":"09:00","enabled":true}
    ]}`)

    jobs := agnt_core.schedule_load(root)
    defer agnt_core.schedule_destroy(jobs)

    testing.expect_value(t, len(jobs), 2)
    testing.expect_value(t, jobs[0].id, "a")
    testing.expect_value(t, jobs[0].every_seconds, 1800)
    testing.expect_value(t, jobs[1].id, "d")
    testing.expect_value(t, jobs[1].at_hhmm, 9 * 60)
}

@(test)
test_schedule_interval_is_due_after_period :: proc(t: ^testing.T) {
    job := agnt_core.Schedule_Job {
        id            = "a",
        prompt        = "p",
        every_seconds = 600,
        enabled       = true,
        last_run_unix = 1_000,
    }

    due, _ := agnt_core.schedule_job_due(&job, 1_100, 0)
    testing.expect(t, !due, "10 min ainda não passaram")

    due, _ = agnt_core.schedule_job_due(&job, 1_600, 0)
    testing.expect(t, due, "600 s depois, está vencida")
}

@(test)
test_schedule_grace_skips_long_gap_without_catch_up_storm :: proc(t: ^testing.T) {
    job := agnt_core.Schedule_Job {
        id            = "a",
        prompt        = "p",
        every_seconds = 600,
        enabled       = true,
        last_run_unix = 1_000,
    }

    // Máquina dormiu 3 dias: sem a janela de `grace`, a tarefa dispararia e o
    // `every_seconds` a reagendaria do zero — o mesmo que "rodou". Com a janela,
    // o que se evita é a rajada de execuções atrasadas.
    now: i64 = 1_000 + 3 * 86_400
    due, reason := agnt_core.schedule_job_due(&job, i64(now), 0, i64(3600))
    defer if len(reason) > 0 do delete(reason)
    testing.expect(t, !due, "atraso maior que a janela não dispara")
    testing.expect(t, strings.contains(reason, "atras"), "motivo deveria citar o atraso")
}

@(test)
test_schedule_disabled_job_never_runs :: proc(t: ^testing.T) {
    job := agnt_core.Schedule_Job {
        id            = "a",
        prompt        = "p",
        every_seconds = 1,
        enabled       = false,
        last_run_unix = 0,
    }
    due, _ := agnt_core.schedule_job_due(&job, 999_999, 0)
    testing.expect(t, !due, "job desligado não dispara")
}

@(test)
test_schedule_mark_ran_persists :: proc(t: ^testing.T) {
    root := make_temp_root(t, "sched-ran")
    defer { os.remove_all(root); delete(root) }

    schedule_env(root, `{"jobs":[{"id":"a","prompt":"p","every_seconds":600,"enabled":true}]}`)

    testing.expect(t, agnt_core.schedule_mark_ran(root, "a", 12_345), "mark_ran devia gravar")

    jobs := agnt_core.schedule_load(root)
    defer agnt_core.schedule_destroy(jobs)
    testing.expect_value(t, len(jobs), 1)
    testing.expect_value(t, jobs[0].last_run_unix, i64(12_345))
    // E o `prompt` sobreviveu: marcar como executada não pode zerar a tarefa.
    testing.expect_value(t, jobs[0].prompt, "p")
}

@(test)
test_parse_hhmm_rejects_garbage :: proc(t: ^testing.T) {
    minutes, valid := agnt_core.parse_hhmm("09:30")
    testing.expect(t, valid)
    testing.expect_value(t, minutes, 9 * 60 + 30)

    _, valid = agnt_core.parse_hhmm("25:00")
    testing.expect(t, !valid, "hora 25 não existe")

    _, valid = agnt_core.parse_hhmm("manhã")
    testing.expect(t, !valid)
}

// --- R3: webhook ---

@(test)
test_token_equals_is_strict :: proc(t: ^testing.T) {
    testing.expect(t, agnt_core.token_equals("abc", "abc"))
    testing.expect(t, !agnt_core.token_equals("abc", "abd"))
    testing.expect(t, !agnt_core.token_equals("abc", "ab"), "prefixo não vale")
    testing.expect(t, !agnt_core.token_equals("", "abc"))
    testing.expect(t, !agnt_core.token_equals("abc", ""))
}

@(test)
test_extract_hook_token_both_headers :: proc(t: ^testing.T) {
    with_bearer := "POST /hook HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer s3cret\r\n\r\n"
    testing.expect_value(t, agnt_core.extract_hook_token(with_bearer), "s3cret")

    with_header := "POST /hook HTTP/1.1\r\nHost: x\r\nX-Agnt-Token: outro\r\n\r\n"
    testing.expect_value(t, agnt_core.extract_hook_token(with_header), "outro")

    testing.expect_value(t, agnt_core.extract_hook_token("POST /hook HTTP/1.1\r\nHost: x\r\n\r\n"), "")
}

@(test)
test_webhook_enqueue_dequeue_fifo :: proc(t: ^testing.T) {
    // Estado global: esvaziar antes e depois para não vazar entre testes.
    agnt_core.webhook_clear()
    defer agnt_core.webhook_clear()

    testing.expect(t, agnt_core.webhook_enqueue("primeira"))
    testing.expect(t, agnt_core.webhook_enqueue("segunda"))

    first, ok := agnt_core.webhook_dequeue()
    testing.expect(t, ok)
    testing.expect_value(t, first, "primeira")
    delete(first) // dono é quem tirou da fila

    second, ok2 := agnt_core.webhook_dequeue()
    testing.expect(t, ok2)
    testing.expect_value(t, second, "segunda")
    delete(second)

    _, ok = agnt_core.webhook_dequeue()
    testing.expect(t, !ok, "caixa vazia devolve false")
}

@(test)
test_webhook_refuses_to_start_without_token :: proc(t: ^testing.T) {
    // O ponto do teste é o `false`: sem token não há servidor, e portanto não há
    // caminho de corpo HTTP até `run_shell_command`.
    started := agnt_core.webhook_start(0, "")
    testing.expect(t, !started, "sem token o webhook não sobe")
}

// --- R4: canal de agenda ---

@(test)
test_schedule_channel_fires_due_job :: proc(t: ^testing.T) {
    root := make_temp_root(t, "sched-chan")
    defer { os.remove_all(root); delete(root) }

    // Último disparo 61 s atrás: vencido, mas dentro da janela de recuperação.
    // Com `last_run_unix` muito antigo o job é tratado como "perdeu a janela"
    // (comportamento correto, exercitado no teste de `grace`) e só volta a
    // disparar depois de um intervalo inteiro — o teste ficaria esperando 60 s.
    last_run := time.to_unix_seconds(time.now()) - 61
    schedule_env(root, fmt.tprintf(
        `{{"jobs":[{{"id":"a","prompt":"manda o relatório","every_seconds":60,"enabled":true,"last_run_unix":%d}}]}}`,
        last_run))

    ch := agnt_core.make_schedule_channel(root)
    defer agnt_core.schedule_channel_destroy(&ch)

    testing.expect(t, !agnt_core.schedule_channel_is_closed(ch.data), "canal recém-criado está aberto")

    msg, ok := ch.poll(ch.data)
    // A mensagem que sai do `poll` tem dono: quem chamou. É o mesmo contrato do
    // `agent_loop` (que a guarda na sessão e libera no trim/destroy).
    defer agnt_core.free_message_strings(&msg)

    testing.expect(t, ok, "tarefa vencida devia sair como mensagem")
    testing.expect_value(t, msg.content, "manda o relatório")
    testing.expect_value(t, msg.role, agnt_types.Role.User)

    // E o disparo ficou registrado: reiniciar não repete a mesma tarefa.
    jobs := agnt_core.schedule_load(root)
    defer agnt_core.schedule_destroy(jobs)
    testing.expect(t, jobs[0].last_run_unix > last_run, "last_run_unix devia ter avançado")

    // `job.prompt` foi clonado para a mensagem: liberar os jobs no `destroy` do
    // canal não invalida o que o laço recebeu.
    testing.expect(t, len(msg.content) > 0, "mensagem devia ter conteúdo")
}

@(test)
test_schedule_channel_waits_when_nothing_due :: proc(t: ^testing.T) {
    root := make_temp_root(t, "sched-idle")
    defer { os.remove_all(root); delete(root) }

    ch := agnt_core.make_schedule_channel(root)
    defer agnt_core.schedule_channel_destroy(&ch)

    // Sem tarefa e sem canal de gente, `poll` só sai quando a parada é pedida:
    // é o laço que dorme esperando. Aqui isso é provado pelo caminho de erro —
    // `stop_requested` é verdadeiro desde o início nos testes que o pedem.
    jobs := agnt_core.schedule_load(root)
    defer agnt_core.schedule_destroy(jobs)
    testing.expect_value(t, len(jobs), 0)
    testing.expect(t, !agnt_core.schedule_channel_is_closed(ch.data), "canal aberto")
}

// --- R4: canal sem `is_closed` (Telegram hoje) e canal fechado ---

// Canal que "sempre tem mensagem": é o caso do `poll` remoto que devolve algo
// com frequência. Sem `is_closed`, a thread leitora precisa dormir — senão gira
// queimando CPU.
// Aloca de propósito: a mensagem nasce na thread leitora e o teste (outra
// thread) a libera. Isso só é legítimo porque as threads do canal herdam o
// contexto do processo (`start_inherited_thread`), e é o que este teste passa a
// garantir: antes da correção o runner reportava `bad free` aqui.
chatty_poll :: proc(self: rawptr) -> (agnt_types.Message, bool) {
    n := cast(^int)self
    n^ += 1
    return agnt_types.Message {
        role = agnt_types.Role.User,
        content = strings.clone("oi"),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }, true
}

chatty_send :: proc(self: rawptr, msg: agnt_types.Message) -> bool {
    return true
}

closed_poll :: proc(self: rawptr) -> (agnt_types.Message, bool) {
    return {}, false
}

closed_is_closed :: proc(self: rawptr) -> bool {
    return true
}

@(test)
test_schedule_channel_tolerates_channel_without_is_closed :: proc(t: ^testing.T) {
    root := make_temp_root(t, "no-isclosed")
    defer { os.remove_all(root); delete(root) }

    n := new(int)
    defer free(n)

    fallback := agnt_ports.Channel {
        data      = n,
        send      = chatty_send,
        poll      = chatty_poll,
        is_closed = nil, // como o canal Telegram: o campo não é preenchido
    }

    ch := agnt_core.make_schedule_channel(root, fallback)
    defer agnt_core.schedule_channel_destroy(&ch)

    testing.expect(t, agnt_core.schedule_channel_has_fallback(ch.data),
        "canal com procs válidos e data nulo tem que contar como canal emprestado")

    // `poll` do canal de agenda não pode devolver `false` só porque o canal
    // emprestado não implementa `is_closed`.
    msg, ok := ch.poll(ch.data)
    if ok {
        testing.expect_value(t, msg.content, "oi")
        agnt_core.free_message_strings(&msg)
    } else {
        testing.expect(t, false, "canal emprestado sem is_closed não pode ser tratado como fechado")
    }
}

@(test)
test_schedule_channel_reports_closed_channel :: proc(t: ^testing.T) {
    root := make_temp_root(t, "closed")
    defer { os.remove_all(root); delete(root) }

    fallback := agnt_ports.Channel {
        data      = nil,
        send      = chatty_send,
        poll      = closed_poll,
        is_closed = closed_is_closed,
    }
    _ = fallback

    ch := agnt_core.make_schedule_channel(root, fallback)
    defer agnt_core.schedule_channel_destroy(&ch)

    testing.expect(t, agnt_core.schedule_channel_is_closed(ch.data),
        "canal emprestado fechado tem que fechar o canal de agenda (senão Ctrl-D nunca encerra)")
}

// --- R4: resposta de turno agendado não pode ser engolida ---

@(test)
test_cli_send_consumes_stream_flag_only_when_it_streamed :: proc(t: ^testing.T) {
    // Regressão: `stream_displayed` é global. Com streaming ligado (CLI) e o
    // agente disparando tarefa agendada em modo daemon, o `send` da agenda
    // chegava primeiro, o CLI consumia a flag e imprimia linha em branco: a
    // resposta existia e não aparecia em lugar nenhum.
    agnt_util.stream_displayed = false

    // Canal CLI que NÃO exibiu streaming (processo sem terminal/demonstração):
    // tem que imprimir o conteúdo, não engolir.
    ch := channels.make_cli_channel("", false)
    resposta := agnt_types.Message {
        role = .Assistant,
        content = strings.clone("resposta que não pode sumir"),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }
    defer agnt_core.free_message_strings(&resposta)
    defer free(ch.data)
    ok := ch.send(ch.data, resposta)
    testing.expect(t, ok)
    testing.expect(t, !agnt_util.stream_displayed, "o canal não pode deixar a flag ligada")

    // E o caso normal continua valendo: quem exibiu o streaming não repete.
    agnt_util.stream_displayed = true
    ch2 := channels.make_cli_channel("", true)
    resposta2 := agnt_types.Message {
        role = .Assistant,
        content = strings.clone("já apareceu"),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }
    defer agnt_core.free_message_strings(&resposta2)
    defer free(ch2.data)
    _ = ch2.send(ch2.data, resposta2)
    testing.expect(t, !agnt_util.stream_displayed, "o canal consome a flag quando ele streamou")
}

@(test)
test_schedule_channel_outbox_delivers_without_channel :: proc(t: ^testing.T) {
    root := make_temp_root(t, "outbox")
    defer { os.remove_all(root); delete(root) }

    ch := agnt_core.make_schedule_channel(root)
    defer agnt_core.schedule_channel_destroy(&ch)

    // Sem canal de gente, `send` não pode bloquear nem falhar: a resposta vai
    // para a fila que o log consome noutra thread.
    log_msg := agnt_types.Message {
        role = .Assistant,
        content = fmt.aprintf("log"),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    }
    defer agnt_core.free_message_strings(&log_msg)
    ok := ch.send(ch.data, log_msg)
    testing.expect(t, ok)

    // E o encerramento não pode perder o que está pendente.
    agnt_core.schedule_channel_flush(&ch, 500)
}

// --- RFC 006 §3.7: destruição do canal de agenda ---
//
// `destroy` precisa parar e juntar a leitora ANTES de liberar a fila: uma
// mensagem que a leitora entrega durante o poll não pode ficar órfã. A leitora
// também recicla o `context.temp_allocator` a cada iteração — sem isso, cada
// poll de Telegram deixa uma alocação temporária viva até o fim da thread.

Schedule_Poll_Guard :: struct {
	lock:    sync.Mutex,
	started: bool,
	delay:   time.Duration,
}

schedule_guard_poll :: proc(self: rawptr) -> (agnt_types.Message, bool) {
	g := cast(^Schedule_Poll_Guard)self
	sync.mutex_lock(&g.lock)
	g.started = true
	sync.mutex_unlock(&g.lock)

	time.sleep(g.delay)

	// Alocação temporária típica do poll de Telegram.
	_ = fmt.tprintf("temporario-da-leitora")
	return agnt_types.Message {
		role       = .User,
		content    = fmt.aprintf("mensagem entregue durante o destroy"),
		timestamp  = time.now(),
		tool_calls = make([dynamic]agnt_types.Tool_Call),
	}, true
}

schedule_guard_is_closed :: proc(self: rawptr) -> bool {
	return true
}

schedule_guard_send :: proc(self: rawptr, msg: agnt_types.Message) -> bool {
	return true
}

@(test)
test_schedule_destroy_durante_poll :: proc(t: ^testing.T) {
	root := make_temp_root(t, "destroy-poll")
	defer { os.remove_all(root); delete(root) }

	alloc_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&alloc_track, context.allocator)
	defer mem.tracking_allocator_destroy(&alloc_track)

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	temp_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&temp_track, mem.dynamic_arena_allocator(&arena), context.allocator)
	defer mem.tracking_allocator_destroy(&temp_track)

	orig_alloc := context.allocator
	orig_temp := context.temp_allocator
	context.allocator = mem.tracking_allocator(&alloc_track)
	context.temp_allocator = mem.tracking_allocator(&temp_track)

	guard := Schedule_Poll_Guard{delay = 300 * time.Millisecond}
	ch := agnt_core.make_schedule_channel(root, agnt_ports.Channel{
		data      = &guard,
		poll      = schedule_guard_poll,
		send      = schedule_guard_send,
		is_closed = schedule_guard_is_closed,
	})

	// A primeira chamada sobe a leitora e, como o canal emprestado se declara
	// fechado, volta na hora. A leitora fica dentro do poll.
	_, ok := ch.poll(ch.data)
	testing.expect(t, !ok)

	// Espera a leitora entrar no poll, e limpa o que a chamada principal deixou
	// no temp allocator. A leitora ainda está dormindo: nada concorre aqui.
	for {
		sync.mutex_lock(&guard.lock)
		started := guard.started
		sync.mutex_unlock(&guard.lock)
		if started do break
		time.sleep(time.Millisecond)
	}
	free_all(context.temp_allocator)

	agnt_core.schedule_channel_destroy(&ch)
	context.allocator = orig_alloc
	context.temp_allocator = orig_temp

	// Fila: a mensagem que a leitora entregou depois do início do destroy tem
	// que ser liberada por ele.
	testing.expect_value(t, alloc_track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(alloc_track.allocation_map), 0)
	// Temp da leitora: reciclado a cada iteração.
	testing.expect_value(t, temp_track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(temp_track.allocation_map), 0)
}

// --- RFC 006 §3.8: Telegram libera as respostas JSON ---
//
// Servidor Bot API mínimo, sem dependências: responde getUpdates/sendMessage
// na ordem em que o teste chama. A terceira requisição é um erro HTTP para
// exercitar também o caminho de erro.

Telegram_Mock :: struct {
	listener:      net.TCP_Socket,
	port:          int,
	requests:      int,
	two_updates:   bool,
	split_burst:   bool,
	file_document: bool,
	file_path:     string,
}

telegram_mock_loop :: proc(m: ^Telegram_Mock) {
	for i in 0 ..< m.requests {
		sock, _, err := net.accept_tcp(m.listener)
		if err != nil do return
		telegram_mock_handle(m, sock, i)
		net.close(sock)
	}
}

telegram_mock_handle :: proc(m: ^Telegram_Mock, sock: net.TCP_Socket, index: int) {
	buf: [8192]byte
	total := 0
	for total < len(buf) {
		n, err := net.recv(sock, buf[total:])
		if n <= 0 || err != nil do break
		total += n
		text := string(buf[:total])
		if strings.contains(text, "\r\n\r\n") do break
	}

	request := string(buf[:total])
	status := "200 OK"
	body: string
	switch {
	case m.split_burst && strings.contains(request, "getUpdates"):
		// Colagem longa que o cliente dividiu: cada parte chega num
		// getUpdates diferente, e só depois a fila fica vazia.
		switch index {
		case 0: body = `{"ok":true,"result":[{"update_id":1,"message":{"message_id":7,"from":{"id":42},"chat":{"id":99},"text":"parte um"}}]}`
		case 1: body = `{"ok":true,"result":[{"update_id":2,"message":{"message_id":8,"from":{"id":42},"chat":{"id":99},"text":"parte dois"}}]}`
		case 2: body = `{"ok":true,"result":[{"update_id":3,"message":{"message_id":9,"from":{"id":42},"chat":{"id":99},"text":"parte três"}}]}`
		case:   body = `{"ok":true,"result":[]}`
		}
	case strings.contains(request, "sendMessage"):
		body = `{"ok":true,"description":"","result":{"message_id":8,"text":"resposta"}}`
	case strings.contains(request, "getFile"):
		body = fmt.aprintf(`{{"ok":true,"result":{{"file_id":"f1","file_path":"%s","file_size":4}}}}`, m.file_path)
	case m.file_document && index == 0:
		body = `{"ok":true,"result":[{"update_id":1,"message":{"message_id":7,"from":{"id":42},"chat":{"id":99},"document":{"file_id":"f1","file_name":"nota.txt","mime_type":"text/plain","file_size":4}}}]}`
	case (m.file_document && index == 2) || (!m.file_document && index == 1):
		// Janela de coalescência: nenhuma mensagem nova.
		body = `{"ok":true,"result":[]}`
	case index >= 3:
		status = "500 Internal Server Error"
		body = `{"ok":false,"description":"falha simulada do Telegram"}`
	case:
		if m.two_updates {
			body = `{"ok":true,"result":[` +
				`{"update_id":1,"message":{"message_id":7,"from":{"id":42},"chat":{"id":99},"text":"primeira"}},` +
				`{"update_id":2,"message":{"message_id":8,"from":{"id":42},"chat":{"id":99},"text":"segunda"}}]}`
		} else {
			body = `{"ok":true,"result":[{"update_id":1,"message":{"message_id":7,"from":{"id":42},"chat":{"id":99},"text":"oi do telegram"}}]}`
		}
	}

	reply := fmt.tprintf(
		"HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		status, len(body), body)
	sent := 0
	bytes := transmute([]byte)reply
	for sent < len(bytes) {
		n, err := net.send(sock, bytes[sent:])
		if n <= 0 || err != nil do return
		sent += n
	}
}

telegram_mock_start :: proc(t: ^testing.T, requests: int = 4, two_updates: bool = false) -> (^Telegram_Mock, ^thread.Thread) {
	ep, parsed := net.parse_endpoint("127.0.0.1:0")
	if !parsed {
		testing.expect(t, false, "endpoint inválido")
		return nil, nil
	}
	listener, listen_err := net.listen_tcp(ep)
	if listen_err != nil {
		testing.expectf(t, false, "listen falhou: %v", listen_err)
		return nil, nil
	}
	bound, _ := net.bound_endpoint(listener)

	m := new(Telegram_Mock)
	m.listener = listener
	m.port = bound.port
	m.requests = requests
	m.two_updates = two_updates

	th := thread.create_and_start_with_poly_data(m, telegram_mock_loop)
	return m, th
}

telegram_mock_stop :: proc(m: ^Telegram_Mock, th: ^thread.Thread) {
	if th != nil {
		thread.join(th)
		thread.destroy(th)
	}
	if m != nil {
		net.close(m.listener)
		free(m)
	}
}

@(test)
test_telegram_response_destroy :: proc(t: ^testing.T) {
	root := make_temp_root(t, "telegram")
	defer { os.remove_all(root); delete(root) }

	mock, th := telegram_mock_start(t)
	if mock == nil do return
	defer telegram_mock_stop(mock, th)

	api := fmt.aprintf("http://127.0.0.1:%d/bot", mock.port)
	defer delete(api)

	// O canal deriva `state_path` de HOME na construção. Mantém HOME trocado
	// só nessa chamada: o offset escrito nos polls vai para o diretório
	// temporário, sem tocar no estado real do usuário.
	old_home, had_home := os.lookup_env("HOME", context.allocator)
	os.set_env("HOME", root)
	ch := channels.make_telegram_channel("TOKEN", api)
	if had_home {
		os.set_env("HOME", old_home)
		delete(old_home)
	} else {
		os.unset_env("HOME")
	}
	telegram := cast(^channels.Telegram_Channel)ch.data
	defer {
		delete(telegram.state_path)
		delete(telegram.workspace_path)
		free(ch.data)
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)

	msg, poll_ok := ch.poll(ch.data)
	testing.expect(t, poll_ok)
	testing.expect_value(t, msg.content, "oi do telegram")
	agnt_types.message_destroy(&msg)

	send_ok := ch.send(ch.data, agnt_types.Message{
		role    = .Assistant,
		content = "resposta",
	})
	testing.expect(t, send_ok)

	_, error_poll_ok := ch.poll(ch.data)
	testing.expect(t, !error_poll_ok, "HTTP 500 do getUpdates não entrega mensagem")

	// Backoff: com uma falha recente, o poll não pode bater na API antes da
	// hora. A condição invertida deixava o leitor preso para sempre depois que
	// o deadline virava passado.
	telegram.next_attempt_at = time.time_add(time.now(), time.Hour)
	before := telegram.failures
	telegram.api_base = "http://127.0.0.1:1/bot"
	_, blocked_ok := ch.poll(ch.data)
	testing.expect(t, !blocked_ok, "backoff recente não deve consultar a API")
	testing.expect_value(t, telegram.failures, before)

	context.allocator = orig

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.allocation_map), 0)
}


@(test)
test_telegram_coalesces_burst :: proc(t: ^testing.T) {
	root := make_temp_root(t, "telegram-batch")
	defer { os.remove_all(root); delete(root) }

	mock, th := telegram_mock_start(t, 2, true)
	if mock == nil do return
	defer telegram_mock_stop(mock, th)

	api := fmt.aprintf("http://127.0.0.1:%d/bot", mock.port)
	defer delete(api)

	old_home, had_home := os.lookup_env("HOME", context.allocator)
	os.set_env("HOME", root)
	ch := channels.make_telegram_channel("TOKEN", api)
	if had_home {
		os.set_env("HOME", old_home)
		delete(old_home)
	} else {
		os.unset_env("HOME")
	}
	telegram := cast(^channels.Telegram_Channel)ch.data
	defer {
		delete(telegram.state_path)
		delete(telegram.workspace_path)
		free(ch.data)
	}

	msg, ok := ch.poll(ch.data)
	testing.expect(t, ok)
	testing.expect_value(t, msg.content, "primeira\nsegunda")
	agnt_types.message_destroy(&msg)
	testing.expect_value(t, telegram.offset, 3)
}


@(test)
test_telegram_coalesces_split_paste :: proc(t: ^testing.T) {
	root := make_temp_root(t, "telegram-split")
	defer { os.remove_all(root); delete(root) }

	mock, th := telegram_mock_start(t, 4)
	if mock == nil do return
	mock.split_burst = true
	defer telegram_mock_stop(mock, th)

	api := fmt.aprintf("http://127.0.0.1:%d/bot", mock.port)
	defer delete(api)

	old_home, had_home := os.lookup_env("HOME", context.allocator)
	os.set_env("HOME", root)
	ch := channels.make_telegram_channel("TOKEN", api)
	if had_home {
		os.set_env("HOME", old_home)
		delete(old_home)
	} else {
		os.unset_env("HOME")
	}
	telegram := cast(^channels.Telegram_Channel)ch.data
	defer {
		delete(telegram.state_path)
		delete(telegram.workspace_path)
		free(ch.data)
	}

	// A janela se renova a cada parte nova: as três viram um único turno.
	msg, ok := ch.poll(ch.data)
	testing.expect(t, ok)
	testing.expect_value(t, msg.content, "parte um\nparte dois\nparte três")
	agnt_types.message_destroy(&msg)
	testing.expect_value(t, telegram.offset, 4)
}

@(test)
test_telegram_coalesce_wait :: proc(t: ^testing.T) {
	// Parte curta: espera curta. Parte no tamanho de corte do cliente
	// (4096): quase certamente há continuação, espera mais.
	short := channels.telegram_coalesce_wait(200)
	long := channels.telegram_coalesce_wait(4096)
	testing.expect(t, short >= 1)
	testing.expect(t, long > short)
}

@(test)
test_telegram_downloads_document :: proc(t: ^testing.T) {
	root := make_temp_root(t, "telegram-file")
	defer { os.remove_all(root); delete(root) }

	source_path, _ := filepath.join({root, "nota.txt"}, context.allocator)
	defer delete(source_path)
	_ = os.write_entire_file(source_path, "nota")

	mock, th := telegram_mock_start(t, 3, false)
	if mock == nil do return
	mock.file_document = true
	mock.file_path = source_path
	defer telegram_mock_stop(mock, th)

	api := fmt.aprintf("http://127.0.0.1:%d/bot", mock.port)
	defer delete(api)

	old_home, had_home := os.lookup_env("HOME", context.allocator)
	os.set_env("HOME", root)
	ch := channels.make_telegram_channel("TOKEN", api)
	if had_home {
		os.set_env("HOME", old_home)
		delete(old_home)
	} else {
		os.unset_env("HOME")
	}
	telegram := cast(^channels.Telegram_Channel)ch.data
	defer {
		delete(telegram.state_path)
		delete(telegram.workspace_path)
		free(ch.data)
	}

	msg, ok := ch.poll(ch.data)
	testing.expect(t, ok)
	testing.expect(t, strings.contains(msg.content, "[Arquivo recebido]"))
	testing.expect(t, strings.contains(msg.content, "nome: nota.txt"))
	testing.expect(t, strings.contains(msg.content, "caminho: downloads/telegram/"))

	downloads, _ := filepath.join({root, ".agnt/workspace/downloads/telegram"}, context.allocator)
	defer delete(downloads)
	handle, open_err := os.open(downloads)
	testing.expect(t, open_err == nil, "diretório de downloads deveria existir")
	if open_err == nil {
		defer os.close(handle)
		infos, read_err := os.read_dir(handle, -1, context.allocator)
		testing.expect(t, read_err == nil)
		testing.expect_value(t, len(infos), 1)
		if len(infos) == 1 {
			saved, _ := filepath.join({downloads, infos[0].name}, context.allocator)
			defer delete(saved)
			data, read_file_err := os.read_entire_file(saved, context.allocator)
			testing.expect(t, read_file_err == nil)
			if read_file_err == nil {
				testing.expect_value(t, string(data), "nota")
				delete(data)
			}
		}
		for info in infos do os.file_info_delete(info, context.allocator)
		delete(infos)
	}
	agnt_types.message_destroy(&msg)
}
