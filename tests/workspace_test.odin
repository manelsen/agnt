package tests

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"

import tools "../src/adapters/tools"
import agnt_ports "../src/agnt_ports"
import agnt_util "../src/agnt_util"

// --- Confinamento de caminho do workspace ---
//
// Regressão: `read_file("../../../../../etc/hostname")` lia fora do workspace e
// `write_file` criava arquivo fora dele. Ambos comprovados antes da correção.

// Cada teste recebe o SEU diretório. Com um `root` fixo, os cinco testes de
// workspace (que o runner roda em paralelo) apagavam o diretório um do outro:
// a falha migrava de teste para teste entre execuções — chegou a derrubar
// também o teste de symlink. O contador é atômico; o resto é por teste.
WS_SEQ: i32

// Monta um workspace limpo, exclusivo deste teste. O chamador libera com
// `ws_teardown`.
setup_ws :: proc(t: ^testing.T) -> (root: string, ok: bool) {
    n := sync.atomic_add(&WS_SEQ, 1)
    root = fmt.tprintf("/tmp/agnt_ws_test_%d", n)
    _ = os.remove_all(root)
    if err := os.make_directory_all(fmt.tprintf("%s/sub", root)); err != nil && err != .Exist {
        testing.expectf(t, false, "não criou workspace: %v", err)
        return "", false
    }
    conteudo := "conteudo"
    if err := os.write_entire_file(fmt.tprintf("%s/sub/arquivo.txt", root), transmute([]byte)conteudo); err != nil {
        testing.expectf(t, false, "não escreveu arquivo: %v", err)
        return "", false
    }
    return root, true
}

ws_teardown :: proc(root: string) {
    _ = os.remove_all(root)
    // `root` vem de `fmt.tprintf`, que usa o TEMP allocator: não é memória do
    // heap e `delete` nela é "bad free" (o leak detector do `odin test`
    // apontava as 8 ocorrências como bad free, não como vazamento).
}

@(test)
test_workspace_resolve_bloqueia_escapadas :: proc(t: ^testing.T) {
    R, ok := setup_ws(t)
    defer ws_teardown(R)
    _ = ok

    // Casos que precisam ser rejeitados.
    rejected := []string {
        "",
        "..",
        "../x",
        "a/../../x",
        "/etc/passwd",
        "/",
        "../../../../../etc/hostname",
    }
    for requested in rejected {
        path, ok, reason := tools.workspace_resolve(R, requested)
        testing.expectf(t, !ok, "deveria rejeitar %q", requested)
        testing.expectf(t, len(reason) > 0, "rejeição sem motivo: %q", requested)
        testing.expectf(t, len(path) == 0, "rejeitou mas devolveu caminho: %q", requested)
        // `path` é sempre "" e `reason` é literal: nenhum dos dois veio do
        // alocador, e `delete` neles é "bad free" (era o que o leak detector
        // acusava em 7 linhas deste laço).
        _ = path
    }
}

@(test)
test_workspace_resolve_aceita_casos_legitimos :: proc(t: ^testing.T) {
    R, ok := setup_ws(t)
    defer ws_teardown(R)
    _ = ok

    // Os caminhos esperados são montados a partir da raiz DESTE teste: a raiz
    // é única por teste, então não dá para escrever o literal.
    cases := []struct { requested, expected: string } {
        {".", fmt.tprintf("%s/", R)},
        {"./sub/./arquivo.txt", fmt.tprintf("%s/sub/arquivo.txt", R)},
        {"sub/../sub/arquivo.txt", fmt.tprintf("%s/sub/arquivo.txt", R)},
        {"sub//arquivo.txt", fmt.tprintf("%s/sub/arquivo.txt", R)},
        {"novo/arquivo.md", fmt.tprintf("%s/novo/arquivo.md", R)},
    }
    for c in cases {
        path, ok, reason := tools.workspace_resolve(R, c.requested)
        testing.expectf(t, ok, "deveria aceitar %q (motivo: %s)", c.requested, reason)
        testing.expect_value(t, path, c.expected)
        delete(path)
        delete(reason)
    }
}

@(test)
test_workspace_resolve_prefixo_parecido_nao_confunde :: proc(t: ^testing.T) {
    // Raiz ".../workspace" não pode aceitar ".../workspace-evil".
    path, ok, _ := tools.workspace_resolve("/w/workspace", "../workspace-evil/x")
    testing.expect(t, !ok, "aceitou irmão com prefixo parecido")
    delete(path)
}

@(test)
test_workspace_symlink_para_fora_bloqueia :: proc(t: ^testing.T) {
    root, ok := setup_ws(t)
    if !ok do return
    defer ws_teardown(root)

    // Link dentro do workspace apontando para /etc.
    link_path := fmt.tprintf("%s/escape", root)
    if err := os.symlink("/etc", link_path); err != nil {
        // Plataforma sem symlink: não falha o teste, apenas não cobre.
        return
    }

    path, allowed, reason := tools.workspace_resolve(root, "escape/passwd")
    testing.expectf(t, !allowed, "symlink para fora deveria ser rejeitado (motivo: %s)", reason)
    delete(path)
    // `reason` é literal de `workspace_resolve` quando a rejeição vem antes de
    // qualquer alocação: não liberar.
}

@(test)
test_workspace_symlink_interno_permitido :: proc(t: ^testing.T) {
    root, ok := setup_ws(t)
    if !ok do return
    defer ws_teardown(root)

    if err := os.symlink(fmt.tprintf("%s/sub", root), fmt.tprintf("%s/atalho", root)); err != nil {
        return
    }

    path, allowed, reason := tools.workspace_resolve(root, "atalho/arquivo.txt")
    testing.expectf(t, allowed, "symlink interno deveria ser permitido (motivo: %s)", reason)
    delete(path)
    // `reason` é literal de `workspace_resolve` quando a rejeição vem antes de
    // qualquer alocação: não liberar.
}

@(test)
test_tool_read_file_nao_escapa :: proc(t: ^testing.T) {
    root, ok := setup_ws(t)
    if !ok do return
    defer ws_teardown(root)

    workspace_tools := tools.make_workspace_tools(root)
    defer {
        // `make_workspace_tools` cria UM `Workspace_Tool_Data` e o compartilha
        // entre todos os tools: liberar por tool é double free (o leak
        // detector apontava 2 bad frees por teste). Libera uma vez.
        if len(workspace_tools) > 0 do free(workspace_tools[0].data)
        delete(workspace_tools)
    }

    read_tool: agnt_ports.Tool
    for tool in workspace_tools {
        if tool.name == "read_file" { read_tool = tool }
    }
    testing.expect(t, read_tool.execute != nil)

    // Dentro: funciona.
    good := read_tool.execute(read_tool.data, `{"path":"sub/arquivo.txt"}`)
    testing.expect_value(t, good.success, true)
    testing.expect_value(t, good.output, "conteudo")
    delete(good.output)

    // Fora: rejeita, com mensagem útil.
    bad := read_tool.execute(read_tool.data, `{"path":"../../../../../etc/hostname"}`)
    testing.expectf(t, !bad.success, "leu fora do workspace: %s", bad.output)
    testing.expect(t, len(bad.error) > 0)
    delete(bad.output)
    delete(bad.error)
}

@(test)
test_tool_write_file_nao_escapa :: proc(t: ^testing.T) {
    root, ok := setup_ws(t)
    if !ok do return
    defer ws_teardown(root)

    outside := "/tmp/agnt_escreveu_fora.txt"
    _ = os.remove(outside)

    workspace_tools := tools.make_workspace_tools(root)
    defer {
        // `make_workspace_tools` cria UM `Workspace_Tool_Data` e o compartilha
        // entre todos os tools: liberar por tool é double free (o leak
        // detector apontava 2 bad frees por teste). Libera uma vez.
        if len(workspace_tools) > 0 do free(workspace_tools[0].data)
        delete(workspace_tools)
    }

    write_tool: agnt_ports.Tool
    for tool in workspace_tools {
        if tool.name == "write_file" { write_tool = tool }
    }

    args := fmt.aprintf(`%s%s%s`, `{"path":"../../../../..`, outside, `","content":"escapou"}`)
    defer delete(args)

    bad := write_tool.execute(write_tool.data, args)
    testing.expect(t, !bad.success, "escreveu fora do workspace")
    delete(bad.output)
    delete(bad.error)

    _, stat_err := os.stat(outside, context.allocator)
    testing.expect(t, stat_err != nil, "arquivo apareceu fora do workspace")
}

// --- Arquivos temporários seguros (1.3 / 1.2 do DEPLOY.md) ---

@(test)
test_temp_file_modo_e_nome_aleatorio :: proc(t: ^testing.T) {
    payload := `{"historico":"conversa inteira"}`
    path, ok := agnt_util.temp_file_write_once("agnt_test_tmp", transmute([]byte)payload)
    testing.expect(t, ok, "deveria criar o temporário")
    if !ok do return
    defer {
        _ = os.remove(path)
        delete(path)
    }

    // 0600: só o dono lê. Antes era 0644 (write_entire_file + umask 022).
    info, err := os.stat(path, context.allocator)
    testing.expect(t, err == nil, "arquivo deveria existir")
    if err == nil {
        testing.expect(t, .Read_Other not_in info.mode, "não pode ser legível por outros")
        testing.expect(t, .Read_Group not_in info.mode, "não pode ser legível pelo grupo")
        testing.expect(t, .Write_User in info.mode)
        testing.expect(t, .Read_User in info.mode)
    }

    // Conteúdo íntegro.
    content, read_err := os.read_entire_file(path, context.allocator)
    defer delete(content)
    testing.expect(t, read_err == nil)
    testing.expect_value(t, string(content), payload)
}

@(test)
test_temp_file_nomes_distintos :: proc(t: ^testing.T) {
    // Nome previsível permitia pré-criar symlink em /tmp. mkstemp garante
    // unicidade atômica.
    many := make([dynamic]string, 0, 8)
    defer {
        for p in many {
            _ = os.remove(p)
            delete(p)
        }
        delete(many)
    }
    payload := "x"
    for _ in 0..<8 {
        path, ok := agnt_util.temp_file_write_once("agnt_test_uniq", transmute([]byte)payload)
        testing.expect(t, ok)
        if ok do append(&many, path)
    }
    for i in 0..<len(many) {
        for j in i + 1..<len(many) {
            testing.expect(t, many[i] != many[j], "mkstemp devolveu nome repetido")
        }
    }
}
