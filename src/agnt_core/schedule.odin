package agnt_core

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

import "../agnt_util"

// Agenda persistida.
//
// Sem isto, "me mande o resumo toda segunda às 9h" não existe: o agente só sabe
// esperar alguém digitar. Com um arquivo de agenda e um canal que devolve a
// tarefa vencida, o mesmo `agent_loop` passa a trabalhar sozinho.
//
// Decisões (docs/RFC-005-agente-como-processo.md §2.4 e §2.5):
//
//  * `last_run_unix` é gravado ANTES de rodar — repetir uma ação externa é pior
//    que pular uma;
//  * atraso maior que `grace` não dispara (sem "catch-up" de três resumos
//    diários depois de três dias desligado);
//  * dois formatos só: intervalo (`every_seconds`) e hora do dia (`at_hhmm`).
//    Cron completo é outro parser e outro produto.
SCHEDULE_FILE :: "schedule.json"

// Janela de recuperação padrão: uma tarefa perdida há menos de 1 h roda na
// partida; perdida há mais, é registrada e pulada.
DEFAULT_SCHEDULE_GRACE :: 3600

Schedule_Job :: struct {
    id:            string,
    prompt:        string,
    every_seconds: int,      // > 0: dispara a cada N segundos
    at_hhmm:       int,      // >= 0: minuto do dia (0..1439); -1 quando não usado
    enabled:       bool,
    last_run_unix: i64,
    // `every` usa relógio monotônico, para uma mudança de hora não disparar
    // (ou pular) um intervalo. Não é persistido: reinício reseta o relógio,
    // e `last_run_unix` cobre o caso de recuperação.
    next_monotonic: i64,
}

// Aviso de fuso emitido uma vez só: sem isso, cada conferida de um job
// `at_hhmm` imprimiria a mesma linha.
tz_warned: bool

// Mesmo dia local entre dois instantes (compara ano/mês/dia no fuso local).
same_local_day :: proc(a_unix: i64, b_unix: i64) -> bool {
    if da, ok_a := local_datetime(a_unix); ok_a {
        if db, ok_b := local_datetime(b_unix); ok_b {
            return da.year == db.year && da.month == db.month && da.day == db.day
        }
    }
    return false
}

// Data/hora no fuso local, ou UTC quando o fuso não está disponível.
//
// Três chamadas separadas a `datetime_to_tz` (dia, hora, minuto) custam três
// conversões; uma só, devolvendo o `DateTime` convertido, custa uma.
local_datetime :: proc(unix_seconds: i64) -> (dt: datetime.DateTime, ok: bool) {
    base, base_ok := time.time_to_datetime(time.unix(unix_seconds, 0))
    if !base_ok do return {}, false
    if region, region_ok := schedule_local_region(); region_ok {
        if local, converted := timezone.datetime_to_tz(base, region); converted {
            return local, true
        }
    }
    return base, true
}

schedule_path :: proc(state_root: string, allocator := context.allocator) -> string {
    return fmt.aprintf("%s/%s", state_root, SCHEDULE_FILE, allocator = allocator)
}

parse_hhmm :: proc(text: string) -> (minute_of_day: int, ok: bool) {
    trimmed := strings.trim_space(text)
    colon := strings.index_byte(trimmed, ':')
    if colon <= 0 || colon + 1 >= len(trimmed) do return -1, false

    hour, hour_ok := strconv.parse_int(trimmed[:colon])
    minute, minute_ok := strconv.parse_int(trimmed[colon + 1:])
    if !hour_ok || !minute_ok do return -1, false
    if hour < 0 || hour > 23 || minute < 0 || minute > 59 do return -1, false
    return hour * 60 + minute, true
}

format_hhmm :: proc(minute_of_day: int) -> string {
    if minute_of_day < 0 do return ""
    return fmt.aprintf("%02d:%02d", minute_of_day / 60, minute_of_day % 60)
}

// Lê a agenda. Arquivo ausente = agenda vazia (não é erro). Entrada inválida é
// **pulada com aviso**, não derruba as outras: um `at_hhmm` mal digitado não pode
// fazer o agente subir sem agenda nenhuma.
schedule_load :: proc(state_root: string) -> []Schedule_Job {
    return schedule_load_with(state_root, true)
}

// `warn = false` para quem recarrega a agenda por conta própria (marcar como
// executada grava e relê): sem isso, uma entrada inválida imprimia o mesmo aviso
// a cada gravação, e o aviso deixava de significar "aconteceu agora".
schedule_load_with :: proc(state_root: string, warn: bool) -> []Schedule_Job {
    jobs := make([dynamic]Schedule_Job)
    if len(state_root) == 0 do return jobs[:]

    path := schedule_path(state_root, context.temp_allocator)
    data, read_err := os.read_entire_file(path, context.allocator)
    if read_err != nil do return jobs[:]
    defer delete(data)

    root, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
    if parse_err != nil {
        if warn do fmt.printf("[Agenda] %s inválido (%v); agenda vazia.\n", path, parse_err)
        return jobs[:]
    }
    defer json.destroy_value(root)

    obj, is_obj := root.(json.Object)
    if !is_obj do return jobs[:]

    jobs_value, has_jobs := obj["jobs"]
    if !has_jobs do return jobs[:]
    jobs_arr, is_arr := jobs_value.(json.Array)
    if !is_arr do return jobs[:]

    for entry in jobs_arr {
        entry_obj, entry_ok := entry.(json.Object)
        if !entry_ok do continue

        job := Schedule_Job{ at_hhmm = -1, enabled = true }

        if v, h := entry_obj["id"]; h {
            if s, is_s := v.(json.String); is_s do job.id = strings.clone(s)
        }
        if v, h := entry_obj["prompt"]; h {
            if s, is_s := v.(json.String); is_s do job.prompt = strings.clone(s)
        }
        if v, h := entry_obj["enabled"]; h {
            if b, is_b := v.(json.Boolean); is_b do job.enabled = bool(b)
        }
        if v, h := entry_obj["every_seconds"]; h {
            #partial switch n in v {
            case json.Integer: job.every_seconds = int(n)
            case json.Float:   job.every_seconds = int(n)
            }
        }
        if v, h := entry_obj["at_hhmm"]; h {
            if s, is_s := v.(json.String); is_s {
                if minute, ok := parse_hhmm(s); ok {
                    job.at_hhmm = minute
                } else {
                    if warn do fmt.printf("[Agenda] '%s': at_hhmm %q inválido (esperado HH:MM); entrada pulada.\n", job.id, s)
                    schedule_job_destroy(&job)
                    continue
                }
            }
        }
        if v, h := entry_obj["last_run_unix"]; h {
            #partial switch n in v {
            case json.Integer: job.last_run_unix = i64(n)
            case json.Float:   job.last_run_unix = i64(n)
            }
        }

        if len(job.id) == 0 || len(job.prompt) == 0 {
            fmt.println("[Agenda] entrada sem 'id' ou 'prompt' pulada.")
            schedule_job_destroy(&job)
            continue
        }
        if job.every_seconds <= 0 && job.at_hhmm < 0 {
            fmt.printf("[Agenda] '%s' não tem 'every_seconds' nem 'at_hhmm'; pulada.\n", job.id)
            schedule_job_destroy(&job)
            continue
        }

        append(&jobs, job)
    }

    return jobs[:]
}

schedule_job_destroy :: proc(job: ^Schedule_Job) {
    if len(job.id) > 0 do delete(job.id)
    if len(job.prompt) > 0 do delete(job.prompt)
    job^ = {}
}

schedule_destroy :: proc(jobs: []Schedule_Job) {
    for i in 0 ..< len(jobs) do schedule_job_destroy(&jobs[i])
    delete(jobs)
}

// Hora local em minutos desde a meia-noite.
//
// `time.Time` do Odin é UTC puro: não há `to_local`. O fuso vem de
// `core:time/timezone`, que lê `/etc/localtime` (ou `TZ`) e converte para um
// `datetime.DateTime` com o offset aplicado.
//
// Custo: carregar a região é ler um arquivo. `schedule_local_region` guarda o
// resultado por processo — a agenda é conferida a cada segundo e não faz sentido
// reler o tzif a cada conferida.
Local_Region :: struct {
    region: ^datetime.TZ_Region,
    tried:  bool,
    ok:     bool,
}

local_region: Local_Region

schedule_local_region :: proc() -> (tz_region: ^datetime.TZ_Region, ok: bool) {
    if local_region.tried do return local_region.region, local_region.ok
    local_region.tried = true

    // `"local"` é o nome reservado que o `timezone` resolve para
    // `/etc/localtime` (ou `TZ`). Devolve `nil, true` quando o fuso é UTC.
    loaded_region, loaded := timezone.region_load("local", context.allocator)
    local_region.region = loaded_region
    // UTC não é erro: `region_load("local")` devolve `nil, true` e a conversão
    // depois não roda — por isso `ok` só é verdadeiro com região de verdade.
    local_region.ok = loaded && loaded_region != nil
    return loaded_region, local_region.ok
}

// Minutos desde a meia-noite na hora LOCAL. Sem fuso disponível, devolve UTC e
// o chamador registra uma vez (ver `minute_of_day_local_ok`).
minute_of_day_local :: proc(now: time.Time) -> (minutes: int, ok: bool) {
    _, region_ok := schedule_local_region()
    local, converted := local_datetime(time.to_unix_seconds(now))
    if !converted do return 0, false
    return int(local.hour) * 60 + int(local.minute), region_ok
}

// Decide se o job está vencido.
//
// `now_unix` é o relógio de parede (para `at_hhmm` e para a janela de
// recuperação); `monotonic_seconds` é o relógio monotônico do processo (para
// `every_seconds`). Devolve `reason` preenchido quando pulou por atraso — o log
// precisa dizer que decidiu não rodar, senão "não rodou" e "não existe" ficam
// indistinguíveis.
schedule_job_due :: proc(
    job: ^Schedule_Job,
    now_unix: i64,
    monotonic_seconds: i64,
    grace_seconds: i64 = DEFAULT_SCHEDULE_GRACE,
) -> (due: bool, reason: string) {
    if !job.enabled do return false, ""

    if job.every_seconds > 0 {
        if job.next_monotonic == 0 && job.last_run_unix > 0 {
            // Recém-carregado com histórico: considera vencido se o último
            // disparo está mais velho que o intervalo.
            elapsed := now_unix - job.last_run_unix
            if elapsed < i64(job.every_seconds) do return false, ""
        }
        if job.next_monotonic > 0 && monotonic_seconds < job.next_monotonic do return false, ""

        // Recuperação: se o último disparo ficou muito para trás, não corre
        // atrás de todas as execuções perdidas.
        if job.last_run_unix > 0 {
            elapsed := now_unix - job.last_run_unix
            if elapsed > i64(job.every_seconds) + grace_seconds {
                // `atraso_unix` é relógio de parede e não significa "o agente
                // estava parado": `last_run_unix` é gravado a partir do relógio
                // normal, então uma agenda escrita à mão com data antiga
                // aparece aqui como atraso gigante. O motivo tem dono — quem
                // escreveu a entrada — e o evento é registrado uma vez só,
                // porque o chamador marca `last_run_unix` em seguida.
                return false, fmt.aprintf(
                    "atraso_unix %ds excede intervalo %ds + janela %ds",
                    elapsed - i64(job.every_seconds), job.every_seconds, grace_seconds)
            }
        }
        return true, ""
    }

    // `at_hhmm`: dispara na primeira vez que o minuto do dia alcança o alvo,
    // uma vez por dia.
    target := job.at_hhmm
    current, tz_ok := minute_of_day_local(time.unix(now_unix, 0))
    if !tz_ok && !tz_warned {
        tz_warned = true
        fmt.println("[Agenda] fuso local indisponível; `at_hhmm` será comparado em UTC.")
    }
    if current != target do return false, ""

    // `last_run_unix` no mesmo dia local já rodou.
    if job.last_run_unix > 0 {
        same_day := same_local_day(job.last_run_unix, now_unix)
        if same_day do return false, ""
    }
    return true, ""
}

// Grava `last_run_unix` na agenda em disco. Chamado ANTES de rodar a tarefa
// (RFC §2.4): se o processo morrer no meio, a tarefa não repete.
schedule_mark_ran :: proc(state_root: string, job_id: string, when_unix: i64) -> bool {
    if len(state_root) == 0 do return false

    jobs := schedule_load_with(state_root, false)
    defer schedule_destroy(jobs)

    for i in 0 ..< len(jobs) {
        if jobs[i].id == job_id {
            jobs[i].last_run_unix = when_unix
        }
    }
    return schedule_write(state_root, jobs)
}

// Reescreve o arquivo inteiro, atômico (temporário + rename). A agenda é
// pequena; reescrever é mais simples que editar no lugar e não deixa o arquivo
// meio atualizado.
schedule_write :: proc(state_root: string, jobs: []Schedule_Job) -> bool {
    sb := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&sb)

    strings.write_string(&sb, `{"jobs":[`)
    for job, i in jobs {
        if i > 0 do strings.write_string(&sb, ",")
        strings.write_string(&sb, `{"id":"`)
        escaped_id := agnt_util.json_escape(job.id)
        strings.write_string(&sb, escaped_id)
        delete(escaped_id)
        strings.write_string(&sb, `","prompt":"`)
        escaped_prompt := agnt_util.json_escape(job.prompt)
        strings.write_string(&sb, escaped_prompt)
        delete(escaped_prompt)
        strings.write_string(&sb, `","enabled":`)
        strings.write_string(&sb, job.enabled ? "true" : "false")
        if job.every_seconds > 0 {
            fmt.sbprintf(&sb, `,"every_seconds":%d`, job.every_seconds)
        }
        if job.at_hhmm >= 0 {
            fmt.sbprintf(&sb, `,"at_hhmm":"%s"`, format_hhmm(job.at_hhmm))
        }
        fmt.sbprintf(&sb, `,"last_run_unix":%d}`, job.last_run_unix)
    }
    strings.write_string(&sb, `]}`)

    path := schedule_path(state_root, context.temp_allocator)
    tmp_path := fmt.tprintf("%s.tmp", path)
    if os.write_entire_file(tmp_path, transmute([]byte)strings.to_string(sb)) != nil {
        return false
    }
    _ = os.chmod(tmp_path, {.Read_User, .Write_User})
    if err := os.rename(tmp_path, path); err != nil {
        _ = os.remove(tmp_path)
        return false
    }
    return true
}
