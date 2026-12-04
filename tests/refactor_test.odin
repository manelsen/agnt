package tests

// Testes das duas consolidações desta rodada:
//
//  1. `json_escape` era código copiado em QUATRO lugares (duas cópias idênticas
//     byte a byte, uma idêntica com outro nome, uma quarta em `session_store`);
//     agora é uma função em `agnt_util`.
//  2. "fronteira de turno" era implementada duas vezes (`trim_history` e
//     `session_valid_prefix`); agora é `session_cut_frontier`.
//
// Ambos os casos são de fronteira: o erro não aparece como "feio", aparece como
// JSON inválido ou 400 do provedor.

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"

import agnt_core "../src/agnt_core"
import agnt_types "../src/agnt_types"
import agnt_util "../src/agnt_util"

// --- json_escape ---

@(test)
test_json_escape_cases_obrigatorios :: proc(t: ^testing.T) {
    cases := []struct {
        entrada, esperado: string,
    }{
        {"", ""},
        {"simples", "simples"},
        {`aspas "duplas"`, `aspas \"duplas\"`},
        {`barra \ invertida`, `barra \\ invertida`},
        {"quebra\nde linha", `quebra\nde linha`},
        {"tab\there", `tab\there`},
        {"cr\rlf", `cr\rlf`},
        {"back\bspace", `back\bspace`},
        {"form\ffeed", `form\ffeed`},
        // Controle cru é JSON inválido: tem que virar \uXXXX.
        {"ctrl\x01aqui", `ctrl\u0001aqui`},
        {"del\x7f", `del\u007f`},
        // UTF-8 passa intacto (JSON aceita unicode direto).
        {"ação, ção, 日本語", "ação, ção, 日本語"},
    }

    for c in cases {
        got := agnt_util.json_escape(c.entrada)
        defer delete(got)
        if got != c.esperado {
            testing.expectf(t, false, "escape de %q: esperava %q, veio %q", c.entrada, c.esperado, got)
        }
    }
}

@(test)
test_json_escape_produces_valid_json :: proc(t: ^testing.T) {
    // O teste que importa: o resultado tem que formar JSON válido quando
    // embutido numa string. Um escape esquecido vira requisição recusada.
    nasty := "aspas\" barra\\ nova\nlinha\ttab\x02controle 日本語 \x7f"

    escaped := agnt_util.json_escape(nasty)
    defer delete(escaped)

    doc := strings.concatenate({`{"texto":"`, escaped, `"}`}, context.allocator)
    defer delete(doc)

    root, err := json.parse(transmute([]byte)doc, json.DEFAULT_SPECIFICATION, true)
    if err != nil {
        testing.expectf(t, false, "escape gerou JSON inválido: %v", err)
        return
    }
    defer json.destroy_value(root)

    obj, ok := root.(json.Object)
    testing.expect(t, ok)
    if !ok do return

    value, has := obj["texto"]
    testing.expect(t, has)
    text, is_str := value.(json.String)
    testing.expect(t, is_str)
    // Ida e volta: o texto volta idêntico ao original.
    testing.expect_value(t, string(text), nasty)
}

@(test)
test_json_escape_used_by_sessao_e_provider :: proc(t: ^testing.T) {
    // Garantia de que a consolidação não deixou caminho antigo: a sessão e a
    // agenda gravam JSON que precisa voltar pelo parser.
    root := make_temp_root(t, "escape")
    defer { os.remove_all(root); delete(root) }

    session := agnt_types.Session {
        id       = strings.clone(`nome "estranho"`),
        messages = make([dynamic]agnt_types.Message),
        metadata = make(map[string]string),
    }
    defer {
        free_messages(session.messages[:])
        delete(session.messages)
        delete(session.id)
    }
    append(&session.messages, msg_user("linha 1\nlinha 2\tcom \"aspas\" e \\ barra"))

    testing.expect(t, agnt_core.session_save(&session, root))

    loaded, ok := agnt_core.session_load(root)
    defer agnt_core.session_destroy(&loaded)
    testing.expect(t, ok, "JSON com escape tem que voltar pelo parser")
    testing.expect_value(t, len(loaded.messages), 1)
    testing.expect_value(t, loaded.messages[0].content, "linha 1\nlinha 2\tcom \"aspas\" e \\ barra")
    testing.expect_value(t, loaded.id, `nome "estranho"`)
}

// --- session_cut_frontier ---

@(test)
test_cut_frontier_avanca_sobre_turno_de_tool :: proc(t: ^testing.T) {
    msgs := make([dynamic]agnt_types.Message)
    defer { free_messages(msgs[:]); delete(msgs) }

    append(&msgs, msg_user("a"))
    append(&msgs, msg_assistant("", {fake_call("c1")}))
    append(&msgs, msg_tool("c1", "ok"))
    append(&msgs, msg_user("b"))

    // Corte pedido no meio do turno de tool (índice 1) tem que avançar até 3,
    // senão o histórico começa com `assistant(tool_calls)` sem resultado.
    testing.expect_value(t, agnt_core.session_cut_frontier(msgs[:], 1), 3)
    // Corte em fronteira limpa fica onde está.
    testing.expect_value(t, agnt_core.session_cut_frontier(msgs[:], 3), 3)
    // Índice além do fim não estoura.
    testing.expect_value(t, agnt_core.session_cut_frontier(msgs[:], 99), 4)
}

@(test)
test_cut_frontier_skip_orphan_tool :: proc(t: ^testing.T) {
    msgs := make([dynamic]agnt_types.Message)
    defer { free_messages(msgs[:]); delete(msgs) }

    append(&msgs, msg_user("a"))
    append(&msgs, msg_tool("c9", "resultado sem assistant"))
    append(&msgs, msg_user("b"))

    // `.Tool` órfã no começo: tem que pular.
    testing.expect_value(t, agnt_core.session_cut_frontier(msgs[:], 1), 2)
}

@(test)
test_trim_history_keeps_history_valid :: proc(t: ^testing.T) {
    // `trim_history` agora usa a mesma fronteira; aqui se verifica o efeito
    // final: o que sobra no histórico é sempre um prefixo válido.
    session := agnt_types.Session {
        id       = strings.clone("s"),
        messages = make([dynamic]agnt_types.Message),
        metadata = make(map[string]string),
    }
    defer agnt_core.session_destroy(&session)

    total := agnt_core.MAX_HISTORY_MESSAGES + 5
    for i in 0 ..< total {
        // Alterna user / assistant+tool para exercitar o corte no meio.
        append(&session.messages, msg_user("pergunta"))
        append(&session.messages, msg_assistant("", {fake_call("c")}))
        append(&session.messages, msg_tool("c", "ok"))
    }

    agent := agnt_core.Agent {
        session = &session,
    }
    agnt_core.trim_history(&agent)

    testing.expect(t, len(session.messages) <= agnt_core.MAX_HISTORY_MESSAGES + 3,
        "trim deveria ter podado")
    testing.expect(t, session.messages[0].role != .Tool,
        "o histórico não pode começar com resultado órfão")
    testing.expect(t, len(session.messages[0].tool_calls) == 0,
        "nem com assistant que declara tool_calls")
    // E o rabo continua inteiro (o trim corta o começo, não o fim).
    testing.expect_value(t, session.messages[len(session.messages)-1].role, agnt_types.Role.Tool)
}

@(test)
test_context_session_preserves_full_history_and_starts_on_user :: proc(t: ^testing.T) {
    // Regressão do "acordar sem lembrar": a visão do provider pode ser
    // limitada, mas não pode podar a sessão persistida nem começar no meio de
    // um turno de tool.
    session := agnt_types.Session {
        id       = strings.clone("s"),
        messages = make([dynamic]agnt_types.Message),
        metadata = make(map[string]string),
    }
    defer agnt_core.session_destroy(&session)

    append(&session.messages, msg_user("tarefa original"))
    append(&session.messages, msg_assistant("", {fake_call("c1")}))
    append(&session.messages, msg_tool("c1", "resultado"))
    append(&session.messages, msg_user("continue"))

    view := agnt_core.context_session(&session, 3)
    defer delete(view.messages)

    testing.expect_value(t, len(session.messages), 4)
    testing.expect_value(t, len(view.messages), 4)
    testing.expect_value(t, view.messages[0].role, agnt_types.Role.User)
    testing.expect_value(t, view.messages[0].content, "tarefa original")
}
