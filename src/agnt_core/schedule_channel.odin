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
    reader_started:  bool,
    outbox_started:  bool,
    // Handle das threads para `destroy` poder esperar por elas. Sem isso, a
    // thread sobrevive ao canal e continua chamando `poll` de um canal que já
    // foi liberado.
    reader:              ^thread.Thread,
    outbox:              ^thread.Thread,
    reader_stop:         bool,
    outbox_stop:         bool,
    backpressure_warned: bool,
    outbox_buf:          [MAX_OUTBOX]string,
    outbox_count:        int,
    outbox_lock:         sync.Mutex,
}

// Sobe as threads sob demanda.
//
// Em produção custa nada (a primeira `poll` sobe a leitora). Em teste evita
// subir thread que ninguém vai consumir — e que o runner contaria como
// vazamento, escondendo vazamento de verdade.
schedule_channel_lazy_start :: proc(s: ^Schedule_Channel) {
    if s.have_fallback && !s.reader_started {
        if t := start_inherited_thread(schedule_reader_loop, s); t != nil {
            s.reader = t
            s.reader_started = true
        }
    }
}

// Exposto para o teste: "canal com procs e `data` nulo conta como canal".
schedule_channel_has_fallback :: proc(self: rawptr) -> bool {
    s := cast(^Schedule_Channel)self
    return s.have_fallback
}

// Respostas geradas sem canal de gente (modo daemon): vão para o log, numa
// thread, para o `sendMessage` do Telegram/Bot API não prender o laço por
// segundos. Capacidade pequena de propósito: se a saída não é consumida, o
// certo é perder a linha de log, não crescer sem limite.
MAX_OUTBOX :: 8

outbox_push :: proc(s: ^Schedule_Channel, text: string) -> bool {
    sync.mutex_lock(&s.outbox_lock)
    defer sync.mutex_unlock(&s.outbox_lock)
    if s.outbox_count >= MAX_OUTBOX do return false
    s.outbox_buf[s.outbox_count] = strings.clone(text)
    s.outbox_count += 1
    return true
}

outbox_pop :: proc(s: ^Schedule_Channel) -> (string, bool) {
    sync.mutex_lock(&s.outbox_lock)
    defer sync.mutex_unlock(&s.outbox_lock)
    if s.outbox_count == 0 do return "", false
    text := s.outbox_buf[0]
    for i in 0 ..< s.outbox_count - 1 {
        s.outbox_buf[i] = s.outbox_buf[i + 1]
    }
    s.outbox_count -= 1
    s.outbox_buf[s.outbox_count] = ""
    return text, true
}

outbox_loop :: proc(t: ^thread.Thread) {
    // Sai quando o canal morre: em teste, `stop_requested()` nunca é verdadeiro,
    // e a thread viveria para sempre (o `join` do `destroy` travaria a suíte).
    s := cast(^Schedule_Channel)t.data
    if s == nil do return
    for !stop_requested() {
        if s.outbox_stop do return
        if text, has := outbox_pop(s); has {
            fmt.printf("[Resposta] %s\n", text)
            delete(text)
            continue
        }
        time.sleep(100 * time.Millisecond)
    }
}



queue_push :: proc(s: ^Schedule_Channel, msg: agnt_types.Message) -> bool {
    sync.mutex_lock(&s.queue_lock)
    defer sync.mutex_unlock(&s.queue_lock)
    if s.queue_count >= MAX_INBOX do return false
    s.queue[s.queue_count] = msg
    s.queue_count += 1
    return true
}

queue_is_full :: proc(s: ^Schedule_Channel) -> bool {
    sync.mutex_lock(&s.queue_lock)
    defer sync.mutex_unlock(&s.queue_lock)
    return s.queue_count >= MAX_INBOX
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
// Cria a thread herdando o contexto do processo.
//
// Sem `init_context`, `core:thread` dá à thread `runtime.default_context()`, ou
// seja, outro alocador. Aí uma mensagem alocada pela leitora e liberada pelo laço
// troca de dono — no runner de teste isso aparece como `bad free`, e é o tipo de
// erro que só explode quando alguém usa alocador com estado (`arena`, `tracking`).
// Herdando, alocar numa thread e liberar na outra é seguro por construção; o core
// cuida de dar um temp allocator seguro à thread nesse caso.
start_inherited_thread :: proc(procedure: proc(t: ^thread.Thread), data: rawptr = nil) -> ^thread.Thread {
    t := thread.create(procedure)
    if t == nil do return nil
    t.data = data
    t.init_context = context
    thread.start(t)
    return t
}

// Uma única thread lê o canal emprestado e outra única consome (`agent_loop`),
// então "ver espaço antes de ler" não perde mensagem: enquanto o leitor está
// parado, a fila só pode esvaziar. Isso permite pressão de volta sem descartar
// nada — e, principalmente, sem liberar na thread uma mensagem que ela alocou.
// Alocar numa thread e liberar na outra é dono trocado: no runner de teste os
// alocadores diferem (`tests/allocator_thread_test.odin` mede isso), e o
// resultado é `bad free`.
schedule_reader_loop :: proc(t: ^thread.Thread) {
    s := cast(^Schedule_Channel)t.data
    if s == nil do return
    for !stop_requested() && !s.reader_stop {
        // O corpo do `for` é um bloco: o `defer` roda a cada poll. As
        // formatações do Telegram (`fmt.tprintf`) morrem aqui, não no fim da
        // thread.
        defer free_all(context.temp_allocator)
        if queue_is_full(s) {
            if !s.backpressure_warned {
                s.backpressure_warned = true
                fmt.println("[Agenda] Fila de entrada cheia; segurando a leitura até o turno atual terminar.")
            }
            time.sleep(200 * time.Millisecond)
            continue
        }

        msg, ok := s.fallback.poll(s.fallback.data)
        if !ok {
            if s.fallback.is_closed != nil && s.fallback.is_closed(s.fallback.data) do return
            time.sleep(100 * time.Millisecond)
            continue
        }
        if !queue_push(s, msg) {
            // Inalcançável com um produtor e um consumidor; se acontecer, a
            // mensagem fica órfã na fila em vez de liberada pelo dono errado.
            fmt.println("[Agenda] Fila cheia inesperadamente; mensagem não entregue.")
            continue
        }
        // Canal "falante" (backlog no Telegram) não pode monopolizar a thread.
        time.sleep(10 * time.Millisecond)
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
    schedule_channel_lazy_start(s)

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
                // `schedule_job_due` aloca o motivo para o chamador decidir o que
                // fazer com ele; sem esta liberação, cada conferida vazava a
                // string (a agenda é conferida a cada segundo).
                delete(reason)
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
        free_all(context.temp_allocator)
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
    if !s.outbox_started {
        s.outbox_started = true
        if t := start_inherited_thread(outbox_loop, s); t != nil {
            s.outbox = t
        }
    }
    // Sem canal de gente (modo daemon): a resposta vai para o log, com marcador
    // para ser greppável — e fora desta thread, para um `sendMessage` lento não
    // segurar o laço.
    if !outbox_push(s, msg.content) do fmt.println("[Agenda] fila de respostas cheia; linha descartada.")
    return true
}

schedule_channel_progress :: proc(self: rawptr, update: agnt_ports.Tool_Progress) -> bool {
    s := cast(^Schedule_Channel)self
    if s.have_fallback && s.fallback.progress != nil {
        return s.fallback.progress(s.fallback.data, update)
    }
    return false
}

schedule_channel_set_progress :: proc(self: rawptr, enabled: bool) -> bool {
    s := cast(^Schedule_Channel)self
    if s.have_fallback && s.fallback.set_progress != nil {
        return s.fallback.set_progress(s.fallback.data, enabled)
    }
    return false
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
    // `data == nil` não significa "sem canal": um canal pode não ter estado
    // próprio e ainda assim implementar poll/send. O que decide é a função.
    if fallback.poll != nil {
        data.fallback = fallback
        data.have_fallback = true
    }
    if len(data.jobs) > 0 {
        fmt.printf("[Agenda] %d tarefa(s) carregada(s).\n", len(data.jobs))
    }

    return agnt_ports.Channel {
        data = data,
        send = schedule_channel_send,
        poll = schedule_channel_poll,
        is_closed = schedule_channel_is_closed,
        progress = schedule_channel_progress,
        set_progress = schedule_channel_set_progress,
    }
}

// Dá um instante para as threads entregarem o que está pendente antes de o canal
// ser liberado. Sem isso, uma resposta gerada e enfileirada segundos antes do
// encerramento some: o processo sai, e "a tarefa rodou" fica sem saída visível.
schedule_channel_flush :: proc(c: ^agnt_ports.Channel, ms: int) {
    if c == nil || c.data == nil || ms <= 0 do return
    s := cast(^Schedule_Channel)c.data
    for _ in 0 ..< ms / 20 {
        sync.mutex_lock(&s.outbox_lock)
        pending := s.outbox_count
        sync.mutex_unlock(&s.outbox_lock)
        if pending == 0 do return
        time.sleep(20 * time.Millisecond)
    }
}

schedule_channel_destroy :: proc(c: ^agnt_ports.Channel) {
    if c.data == nil do return
    s := cast(^Schedule_Channel)c.data

    // Para e junta ANTES de liberar qualquer coisa: a leitora pode estar dentro
    // de `fallback.poll` e entregar uma mensagem depois deste ponto. Se a fila
    // já tivesse sido limpa, essa mensagem ficaria órfã.
    s.reader_stop = true
    s.outbox_stop = true
    if s.reader != nil {
        thread.join(s.reader)
        thread.destroy(s.reader)
        s.reader = nil
    }
    if s.outbox != nil {
        thread.join(s.outbox)
        thread.destroy(s.outbox)
        s.outbox = nil
    }

    // Jobs: `schedule_destroy` já libera id/prompt de cada um.
    schedule_destroy(s.jobs)
    delete(s.state_root)

    // Filas: o que sobrou é dono deste canal (o laço pode ter saído no meio de
    // um turno, com mensagem na fila, ou a leitora pode ter entregado a última
    // durante o join).
    sync.mutex_lock(&s.queue_lock)
    for i in 0 ..< s.queue_count {
        free_message_strings(&s.queue[i])
    }
    s.queue_count = 0
    sync.mutex_unlock(&s.queue_lock)

    sync.mutex_lock(&s.outbox_lock)
    for i in 0 ..< s.outbox_count {
        delete(s.outbox_buf[i])
    }
    s.outbox_count = 0
    sync.mutex_unlock(&s.outbox_lock)

    free(s)
    c.data = nil
}
