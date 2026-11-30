package agnt_core

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../agnt_ports"
import "../agnt_types"

// Canal de agenda e gatilho.
//
// É o mesmo `agent_loop` de sempre: em vez de esperar o usuário digitar, este
// canal devolve a próxima tarefa vencida (ou a mensagem que chegou pelo webhook)
// e dorme quando não há nada. Um segundo laço sobre a mesma `Session` seria
// corrida de dados — `trim_history` e o `append` de mensagens não são
// thread-safe.
//
// Consequência aceita: uma tarefa agendada espera o turno anterior terminar.
// Para um agente doméstico é o comportamento certo: não há dois turnos
// escrevendo na mesma conversa.
Schedule_Channel :: struct {
    state_root: string,
    jobs:       []Schedule_Job,
    grace:      i64,
    last_check: time.Time,
    // mtime do schedule.json na última carga: editar a agenda não exige
    // reiniciar o agente.
    loaded_mtime: i64,
    // Quando o canal está emprestado (por exemplo, CLI), `poll` delega.
    fallback:    agnt_ports.Channel,
    have_fallback: bool,

    // Fila alimentada pela thread que lê o canal emprestado.
    //
    // Sem ela, `poll` do canal CLI bloqueia em `stdin` e uma tarefa vencida
    // nunca dispara enquanto o usuário não digitar. Com ela, a espera é a nossa
    // (`sleep` de 1 s) e as duas fontes — gente e agenda — chegam no mesmo
    // ponto.
    queue:        [MAX_INBOX]agnt_types.Message,
    queue_count:  int,
    queue_lock:   sync.Mutex,
    reader_started: bool,
}

// O `thread.create` do Odin só aceita `proc(^thread.Thread)`; sem closure, o
// alvo vai por global. Só existe um canal de agenda por processo.
active_schedule_channel: ^Schedule_Channel

queue_push :: proc(s: ^Schedule_Channel, msg: agnt_types.Message) -> bool {
    sync.mutex_lock(&s.queue_lock)
    defer sync.mutex_unlock(&s.queue_lock)
    if s.queue_count >= MAX_INBOX do return false
    s.queue[s.queue_count] = msg
    s.queue_count += 1
    return true
}

queue_pop :: proc(s: ^Schedule_Channel) -> (agnt_types.Message, bool) {
    sync.mutex_lock(&s.queue_lock)
    defer sync.mutex_unlock(&s.queue_lock)
    if s.queue_count == 0 do return {}, false
    msg := s.queue[0]
    for i in 0 ..< s.queue_count - 1 {
        s.queue[i] = s.queue[i + 1]
    }
    s.queue_count -= 1
    s.queue[s.queue_count] = {}
    return msg, true
}

// Lê o canal emprestado (stdin, Telegram) numa thread e enfileira.
schedule_reader_loop :: proc(t: ^thread.Thread) {
    s := active_schedule_channel
    if s == nil do return
    for !stop_requested() {
        msg, ok := s.fallback.poll(s.fallback.data)
        if !ok {
            if s.fallback.is_closed != nil && s.fallback.is_closed(s.fallback.data) do return
            time.sleep(100 * time.Millisecond)
            continue
        }
        if !queue_push(s, msg) {
            fmt.println("[Agenda] Fila cheia; mensagem do canal descartada.")
        }
    }
}

SCHEDULE_POLL_INTERVAL :: 1 * time.Second

schedule_mtime :: proc(state_root: string) -> i64 {
    path := schedule_path(state_root, context.temp_allocator)
    info, err := os.stat(path, context.temp_allocator)
    if err != nil do return 0
    return i64(info.modification_time._nsec)
}

schedule_channel_reload :: proc(s: ^Schedule_Channel) {
    mtime := schedule_mtime(s.state_root)
    if mtime == s.loaded_mtime do return
    s.loaded_mtime = mtime

    if len(s.jobs) > 0 do schedule_destroy(s.jobs)
    s.jobs = schedule_load(s.state_root)
    if len(s.jobs) > 0 {
        fmt.printf("[Agenda] %d tarefa(s) carregada(s).\n", len(s.jobs))
    }
}

schedule_channel_poll :: proc(self: rawptr) -> (agnt_types.Message, bool) {
    s := cast(^Schedule_Channel)self

    for {
        if stop_requested() do return {}, false

        // Webhook tem prioridade: é entrada humana, e a pessoa está esperando.
        if text, has := webhook_dequeue(); has {
            msg := agnt_types.Message {
                role      = .User,
                content   = text,
                timestamp = time.now(),
                tool_calls = make([dynamic]agnt_types.Tool_Call),
            }
            fmt.println("[Webhook] nova mensagem.")
            return msg, true
        }

        schedule_channel_reload(s)

        now_unix := time.to_unix_seconds(time.now())

        for i in 0 ..< len(s.jobs) {
            job := &s.jobs[i]
            due, reason := schedule_job_due(job, now_unix, monotonic_seconds(s), s.grace)
            if len(reason) > 0 {
                fmt.printf("[Agenda] '%s' não disparou: %s\n", job.id, reason)
                // Marca como executada para não repetir o aviso a cada segundo.
                job.last_run_unix = now_unix
                _ = schedule_mark_ran(s.state_root, job.id, now_unix)
                s.loaded_mtime = schedule_mtime(s.state_root)
            }
            if !due do continue

            // Grava ANTES de rodar: se o processo morrer no meio da tarefa, ela
            // não repete no próximo boot (RFC 005 §2.4).
            job.last_run_unix = now_unix
            if job.every_seconds > 0 {
                job.next_monotonic = monotonic_seconds(s) + i64(job.every_seconds)
            }
            _ = schedule_mark_ran(s.state_root, job.id, now_unix)
            // A gravação muda o mtime do arquivo; atualizar aqui evita recarregar
            // (e reimprimir "carregada(s)") o que nós mesmos acabamos de escrever.
            s.loaded_mtime = schedule_mtime(s.state_root)

            fmt.printf("[Agenda] disparando '%s'\n", job.id)
            msg := agnt_types.Message {
                role      = .User,
                content   = strings.clone(job.prompt),
                timestamp = time.now(),
                tool_calls = make([dynamic]agnt_types.Tool_Call),
            }
            return msg, true
        }

        // Entrada de gente, entregue pela thread leitora.
        if msg, ok := queue_pop(s); ok do return msg, true

        // Canal emprestado sem thread (não deveria acontecer): leitura direta.
        if s.have_fallback && !s.reader_started {
            msg, ok := s.fallback.poll(s.fallback.data)
            if ok do return msg, true
        }

        // Canal de gente fechou (EOF no stdin, /exit no Telegram). Sem isso o
        // `poll` dormiria para sempre esperando uma agenda que pode não ter
        // tarefa, e o `agent_loop` nunca veria o canal fechado — `Ctrl-D` não
        // encerraria o agente.
        if s.have_fallback && s.fallback.is_closed != nil && s.fallback.is_closed(s.fallback.data) {
            return {}, false
        }

        if stop_requested() do return {}, false
        time.sleep(SCHEDULE_POLL_INTERVAL)
    }
}

// Segundos monotônicos desde a partida do processo. É o que `every_seconds`
// usa: mudar a hora do sistema não deve disparar (nem pular) um intervalo.
process_start_tick: time.Tick

// `time.tick_since` devolve `Duration`, não `Time`: converter direto.
monotonic_seconds :: proc(s: ^Schedule_Channel) -> i64 {
    _ = s
    if process_start_tick == {} do process_start_tick = time.tick_now()
    return i64(time.duration_seconds(time.tick_since(process_start_tick)))
}

schedule_channel_send :: proc(self: rawptr, msg: agnt_types.Message) -> bool {
    s := cast(^Schedule_Channel)self
    if s.have_fallback do return s.fallback.send(s.fallback.data, msg)
    // Sem canal de gente (modo daemon): a resposta vai para o log, com marcador
    // para ser greppável.
    fmt.printf("[Resposta] %s\n", msg.content)
    return true
}

schedule_channel_is_closed :: proc(self: rawptr) -> bool {
    s := cast(^Schedule_Channel)self
    if stop_requested() do return true
    if s.have_fallback && s.fallback.is_closed != nil {
        return s.fallback.is_closed(s.fallback.data)
    }
    return false
}

make_schedule_channel :: proc(
    state_root: string,
    fallback: agnt_ports.Channel = {},
    grace_seconds: i64 = DEFAULT_SCHEDULE_GRACE,
) -> agnt_ports.Channel {
    data := new(Schedule_Channel)
    data.state_root = strings.clone(state_root)
    data.grace = grace_seconds
    data.jobs = schedule_load(state_root)
    data.loaded_mtime = schedule_mtime(state_root)
    if fallback.data != nil {
        data.fallback = fallback
        data.have_fallback = true
        active_schedule_channel = data
        t := thread.create(schedule_reader_loop)
        if t != nil {
            thread.start(t)
            data.reader_started = true
        }
    }
    if len(data.jobs) > 0 {
        fmt.printf("[Agenda] %d tarefa(s) carregada(s).\n", len(data.jobs))
    }

    return agnt_ports.Channel {
        data = data,
        send = schedule_channel_send,
        poll = schedule_channel_poll,
        is_closed = schedule_channel_is_closed,
    }
}

schedule_channel_destroy :: proc(c: ^agnt_ports.Channel) {
    if c.data == nil do return
    s := cast(^Schedule_Channel)c.data
    schedule_destroy(s.jobs)
    delete(s.state_root)
    free(s)
    c.data = nil
}
