package agnt_core

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import "../agnt_types"
import "../agnt_util"

// Persistência da sessão.
//
// Antes: o histórico vivia em RAM (`session.id = "default-cli-session"`, criado
// em `main.odin`). Reiniciar o processo — `systemctl restart`, `Ctrl-C`, queda —
// apagava a conversa; só os fatos em SQLite sobreviviam. Isso impede o agente de
// ser um processo: um agente que esquece o que estava fazendo ao reiniciar não
// pode trabalhar sozinho.
//
// Duas decisões que sustentam o resto (docs/RFC-005-agente-como-processo.md):
//
//  1. gravação **no fim do turno**, não a cada mensagem — no meio de um turno de
//     tool o histórico tem `assistant(tool_calls)` sem os `tool` correspondentes,
//     e a API recusa esse histórico no envio seguinte;
//  2. serialização **à mão**, não `json.marshal` com struct espelho — o espelho
//     desincroniza em silêncio quando o `Message` ganha campo novo.

SESSION_FILE :: "session.json"

session_store_path :: proc(state_root: string, allocator := context.allocator) -> string {
    return fmt.aprintf("%s/%s", state_root, SESSION_FILE, allocator = allocator)
}

role_to_name :: proc(role: agnt_types.Role) -> string {
    switch role {
    case .System:    return "system"
    case .User:      return "user"
    case .Assistant: return "assistant"
    case .Tool:      return "tool"
    }
    return "user"
}

role_from_name :: proc(name: string) -> (role: agnt_types.Role, ok: bool) {
    switch name {
    case "system":    return .System, true
    case "user":      return .User, true
    case "assistant": return .Assistant, true
    case "tool":      return .Tool, true
    }
    return .User, false
}

// --- gravação ---

// JSON da sessão, em memória. Separado de `session_save` para o teste comparar
// o texto sem tocar em disco.
session_to_json :: proc(s: ^agnt_types.Session) -> string {
    sb := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&sb)

    strings.write_string(&sb, `{"id":"`)
    escaped_id := agnt_util.json_escape(s.id)
    defer delete(escaped_id)
    strings.write_string(&sb, escaped_id)
    strings.write_string(&sb, `","messages":[`)

    for msg, i in s.messages {
        if i > 0 do strings.write_string(&sb, ",")
        strings.write_string(&sb, `{"role":"`)
        strings.write_string(&sb, role_to_name(msg.role))
        strings.write_string(&sb, `","content":"`)
        escaped_content := agnt_util.json_escape(msg.content)
        strings.write_string(&sb, escaped_content)
        delete(escaped_content)
        strings.write_string(&sb, `","timestamp":`)
        fmt.sbprintf(&sb, "%d", time.to_unix_seconds(msg.timestamp))

        if len(msg.tool_call_id) > 0 {
            escaped_tcid := agnt_util.json_escape(msg.tool_call_id)
            strings.write_string(&sb, `,"tool_call_id":"`)
            strings.write_string(&sb, escaped_tcid)
            delete(escaped_tcid)
            strings.write_string(&sb, `"`)
        }

        if len(msg.tool_calls) > 0 {
            strings.write_string(&sb, `,"tool_calls":[`)
            for tc, j in msg.tool_calls {
                if j > 0 do strings.write_string(&sb, ",")
                strings.write_string(&sb, `{"id":"`)
                e_id := agnt_util.json_escape(tc.id)
                strings.write_string(&sb, e_id)
                delete(e_id)
                strings.write_string(&sb, `","name":"`)
                e_name := agnt_util.json_escape(tc.function.name)
                strings.write_string(&sb, e_name)
                delete(e_name)
                strings.write_string(&sb, `","arguments":"`)
                e_args := agnt_util.json_escape(tc.function.arguments)
                strings.write_string(&sb, e_args)
                delete(e_args)
                strings.write_string(&sb, `"}`)
            }
            strings.write_string(&sb, `]`)
        }
        strings.write_string(&sb, `}`)
    }

    strings.write_string(&sb, `]}`)
    return strings.clone(strings.to_string(sb))
}

// Cópia local do escape de JSON: os outros existentes vivem em pacotes de
// adapter (`compatible.odin`, `telegram.odin`) e `agnt_core` não deve depender
// deles — o núcleo não conhece transporte. A duplicação é pequena e é a mesma
// regra: controle (< 0x20) e DEL viram `\uXXXX`.

// Grava a sessão de forma atômica: temporário `0600` no mesmo diretório, `sync`,
// e `rename` por cima. Um `kill -9` no meio da escrita deixa o temporário para
// trás, nunca um `session.json` pela metade.
session_save :: proc(s: ^agnt_types.Session, state_root: string) -> bool {
    if len(state_root) == 0 do return false

    data := session_to_json(s)
    defer delete(data)

    path := session_store_path(state_root, context.temp_allocator)
    tmp_path := fmt.tprintf("%s.tmp", path)

    if os.write_entire_file(tmp_path, transmute([]byte)data) != nil {
        fmt.printf("[Sessão] não consegui escrever %s\n", tmp_path)
        return false
    }
    // A conversa é dado sensível: `0600` antes de virar o arquivo final.
    _ = os.chmod(tmp_path, {.Read_User, .Write_User})

    if err := os.rename(tmp_path, path); err != nil {
        fmt.printf("[Sessão] não consegui renomear para %s: %v\n", path, err)
        _ = os.remove(tmp_path)
        return false
    }
    return true
}

// --- carga ---

// Avança `start` até uma fronteira de turno.
//
// Fronteira = ponto onde o histórico continua aceitável pela API, isto é: a
// mensagem em `start` não é `.Tool` (resultado órfão) e não é `assistant` com
// `tool_calls` (que precisaria dos resultados seguintes). Quem poda o começo
// (`trim_history`) e quem procura o rabo inválido (`session_valid_prefix`) usam
// esta mesma função — a regra do que é "meio de um turno" tem um dono.
session_cut_frontier :: proc(msgs: []agnt_types.Message, start: int) -> int {
    // `start` fora do array é normal (histórico curto, orçamento folgado): o
    // índice devolvido tem que ser utilizável para fatiar, não o valor de entrada.
    // Antes de unificar, o `trim_history` só chamava com `start < len`, então o
    // caso nunca aparecia; a função pública aceita qualquer `start`.
    cut := clamp(start, 0, len(msgs))
    for cut < len(msgs) && (msgs[cut].role == .Tool || len(msgs[cut].tool_calls) > 0) {
        cut += 1
    }
    return cut
}

// Normaliza uma lista de mensagens para o formato que a API aceita:
//
//  * mensagem `.Tool` órfã (sem `assistant` anterior que a declare) é descartada;
//  * `assistant` com `tool_calls` só fica se TODOS os ids têm resultado logo
//    depois.
//
// Devolve o índice de corte: `msgs[:corte]` é o prefixo válido. Não aloca nem
// mexe nas mensagens — quem chama decide o que fazer com o rabo.
session_valid_prefix :: proc(msgs: []agnt_types.Message) -> int {
    valid := 0
    i := 0
    for i < len(msgs) {
        msg := msgs[i]

        if len(msg.tool_calls) > 0 {
            // Precisa de resultados para todos os ids, em sequência.
            j := i + 1
            matched := 0
            for j < len(msgs) && msgs[j].role == .Tool {
                matched += 1
                j += 1
            }
            if matched < len(msg.tool_calls) {
                // Turno incompleto: o que veio antes continua válido, daqui
                // para frente não.
                break
            }
            i = j
            valid = i
            continue
        }

        if msg.role == .Tool {
            // Órfã: não há `assistant` imediatamente antes declarando este id.
            break
        }

        i += 1
        valid = i
    }
    return valid
}

// Lê `session.json`. Arquivo ausente é normal (primeira execução). Arquivo
// corrompido **não derruba o agente**: avisa e devolve sessão vazia — perder a
// conversa é ruim, não subir é pior.
session_load :: proc(state_root: string) -> (session: agnt_types.Session, ok: bool) {
    session.id = strings.clone("default-cli-session")
    session.messages = make([dynamic]agnt_types.Message)
    session.metadata = make(map[string]string)

    if len(state_root) == 0 do return session, false

    path := session_store_path(state_root, context.temp_allocator)
    data, read_err := os.read_entire_file(path, context.allocator)
    if read_err != nil do return session, false
    defer delete(data)

    root, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
    if parse_err != nil {
        fmt.printf("[Sessão] %s corrompido (%v); começando conversa nova.\n", path, parse_err)
        return session, false
    }
    defer json.destroy_value(root)

    obj, is_obj := root.(json.Object)
    if !is_obj {
        fmt.printf("[Sessão] %s não é um objeto; começando conversa nova.\n", path)
        return session, false
    }

    if id_value, has := obj["id"]; has {
        if id_str, is_str := id_value.(json.String); is_str {
            delete(session.id)
            session.id = strings.clone(id_str)
        }
    }

    messages_value, has_msgs := obj["messages"]
    if !has_msgs do return session, true
    messages_arr, is_arr := messages_value.(json.Array)
    if !is_arr do return session, true

    for entry in messages_arr {
        entry_obj, entry_ok := entry.(json.Object)
        if !entry_ok do continue

        msg := agnt_types.Message{ tool_calls = make([dynamic]agnt_types.Tool_Call) }

        if role_value, has := entry_obj["role"]; has {
            if role_str, is_str := role_value.(json.String); is_str {
                if role, role_ok := role_from_name(role_str); role_ok {
                    msg.role = role
                }
            }
        }
        if content_value, has := entry_obj["content"]; has {
            if content_str, is_str := content_value.(json.String); is_str {
                msg.content = strings.clone(content_str)
            }
        }
        if ts_value, has := entry_obj["timestamp"]; has {
            #partial switch v in ts_value {
            case json.Integer:
                msg.timestamp = time.unix(i64(v), 0)
            case json.Float:
                msg.timestamp = time.unix(i64(v), 0)
            }
        }
        if tcid_value, has := entry_obj["tool_call_id"]; has {
            if tcid_str, is_str := tcid_value.(json.String); is_str {
                msg.tool_call_id = strings.clone(tcid_str)
            }
        }
        if tc_value, has := entry_obj["tool_calls"]; has {
            if tc_arr, is_arr2 := tc_value.(json.Array); is_arr2 {
                for tc_entry in tc_arr {
                    tc_obj, tc_ok := tc_entry.(json.Object)
                    if !tc_ok do continue
                    call := agnt_types.Tool_Call{ type = strings.clone("function") }
                    if v, h := tc_obj["id"]; h {
                        if s, is_s := v.(json.String); is_s do call.id = strings.clone(s)
                    }
                    if v, h := tc_obj["name"]; h {
                        if s, is_s := v.(json.String); is_s {
                            call.function.name = strings.clone(s)
                        }
                    }
                    if v, h := tc_obj["arguments"]; h {
                        if s, is_s := v.(json.String); is_s {
                            call.function.arguments = strings.clone(s)
                        }
                    }
                    append(&msg.tool_calls, call)
                }
            }
        }

        append(&session.messages, msg)
    }

    // Normaliza: o arquivo pode ter vindo de versão antiga, de edição manual ou
    // de uma cópia interrompida no meio do turno de tool.
    valid := session_valid_prefix(session.messages[:])
    if valid < len(session.messages) {
        discarded := len(session.messages) - valid
        fmt.printf("[Sessão] %d mensagem(ns) incompleta(s) descartada(s) na carga.\n", discarded)
        for i in valid ..< len(session.messages) {
            free_message_strings(&session.messages[i])
        }
        resize(&session.messages, valid)
    }

    fmt.printf("[Sessão] %d mensagem(ns) restaurada(s) de %s\n", len(session.messages), path)
    return session, true
}

// Libera a sessão inteira (mensagens e id). O `metadata` é liberado à parte por
// quem o preencheu, como no resto do agente.
session_destroy :: proc(s: ^agnt_types.Session) {
    for i in 0 ..< len(s.messages) {
        free_message_strings(&s.messages[i])
    }
    delete(s.messages)
    if len(s.id) > 0 do delete(s.id)
    s^ = {}
}
