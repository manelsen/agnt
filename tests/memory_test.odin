package tests

import "core:testing"
import "core:mem"
import "core:strings"
import "core:fmt"
import "core:os"

import core "../src/agnt_core"
import agnt_ports "../src/agnt_ports"
import tools "../src/adapters/tools"

@(test)
test_java_memory_store_e_recall :: proc(t: ^testing.T) {
    dir := "/tmp/agnt_test_mem"
    os.remove_all(dir)
    os.make_directory(dir)
    defer os.remove_all(dir)

    db, ok := core.memory_db_init(dir)
    testing.expect(t, ok, "banco deveria abrir")
    if !ok do return
    defer core.memory_db_close(db)

    stored := core.memory_db_store(db, "linguagem", "O projeto usa Odin", "projeto")
    testing.expect(t, stored, "store deveria funcionar")

    // Mesma chave atualiza em vez de duplicar.
    core.memory_db_store(db, "linguagem", "O projeto usa Odin 2026", "projeto")

    // Busca por palavras da consulta, não pela frase inteira.
    results := core.memory_db_recall(db, "qual a linguagem do projeto?")
    defer core.memory_entries_destroy(&results)

    testing.expect(t, len(results.items) >= 1, "recall deveria encontrar o fato")
    found := false
    for r in results.items {
        if r.key == "linguagem" {
            found = true
            testing.expect_value(t, r.content, "O projeto usa Odin 2026")
        }
    }
    testing.expect(t, found, "fato 'linguagem' deveria estar nos resultados")
}

@(test)
test_java_memory_recall_sem_match :: proc(t: ^testing.T) {
    dir := "/tmp/agnt_test_mem2"
    os.remove_all(dir)
    os.make_directory(dir)
    defer os.remove_all(dir)

    db, ok := core.memory_db_init(dir)
    testing.expect(t, ok)
    if !ok do return
    defer core.memory_db_close(db)

    core.memory_db_store(db, "linguagem", "O projeto usa Odin", "projeto")

    results := core.memory_db_recall(db, "qual a capital da França?")
    defer core.memory_entries_destroy(&results)
    testing.expect_value(t, len(results.items), 0)

    // Consulta só com stopwords não deve varrer o banco.
    empty := core.memory_db_recall(db, "qual é o que?")
    defer core.memory_entries_destroy(&empty)
    testing.expect_value(t, len(empty.items), 0)
}

@(test)
test_java_memory_connect_e_trace :: proc(t: ^testing.T) {
    dir := "/tmp/agnt_test_mem3"
    os.remove_all(dir)
    os.make_directory(dir)
    defer os.remove_all(dir)

    db, ok := core.memory_db_init(dir)
    testing.expect(t, ok)
    if !ok do return
    defer core.memory_db_close(db)

    testing.expect(t, core.memory_db_connect(db, "Marjana", "criou", "Agnt"), "connect deveria funcionar")
    // Relação idêntica não duplica (e não deve dar double-free no cstring).
    testing.expect(t, core.memory_db_connect(db, "Marjana", "criou", "Agnt"), "connect idempotente")

    rels := core.memory_db_trace(db, "quem criou o Marjana?")
    defer core.relations_destroy(&rels)
    testing.expect_value(t, len(rels.items), 1)
    if len(rels.items) == 1 {
        testing.expect_value(t, rels.items[0], "(Marjana) --[criou]--> (Agnt)")
    }

    dump := core.memory_db_dump(db)
    defer delete(dump)
    testing.expect(t, strings.contains(dump, "Marjana"), fmt.tprintf("dump: %q", dump))
}

@(test)
test_query_terms :: proc(t: ^testing.T) {
    terms := core.query_terms("Qual a linguagem DO projeto, afinal?")
    defer {
        for term in terms do delete(term)
        delete(terms)
    }

    // "qual", "a", "do" caem como stopwords/curtas.
    testing.expect_value(t, len(terms), 3)
    if len(terms) == 3 {
        testing.expect_value(t, terms[0], "linguagem")
        testing.expect_value(t, terms[1], "projeto")
        testing.expect_value(t, terms[2], "afinal")
    }
}

// Regressão: `recall`/`trace` devolviam literais em `Tool_Result.output` e o
// agente libera essa string (`delete`) depois de copiar para a sessão. `delete`
// em memória estática derrubava o processo (`__libc_free` + SIGSEGV) assim que
// o modelo chamava `recall` com o banco vazio. O agente faz exatamente o
// `delete` abaixo; se a tool voltar a devolver literal, este teste morre.
@(test)
test_tools_de_memoria_devolvem_string_alocada :: proc(t: ^testing.T) {
    dir := "/tmp/agnt_test_mem_tools"
    os.remove_all(dir)
    os.make_directory(dir)
    defer os.remove_all(dir)

    db, ok := core.memory_db_init(dir)
    testing.expect(t, ok, "banco deveria abrir")
    if !ok do return
    defer core.memory_db_close(db)

    toolset := tools.make_memory_tools(db)
    defer {
        // `make_memory_tools` aloca um único `Memory_Tool_Data` compartilhado.
        if len(toolset) > 0 do free(toolset[0].data)
        delete(toolset)
    }

    vistos := 0
    for tool in toolset {
        switch tool.name {
        case "recall":
            vistos += 1
            result := tool.execute(tool.data, `{"query":"nada"}`)
            testing.expect(t, result.success)
            testing.expect(t, len(result.output) > 0)
            delete(result.output)
        case "trace":
            vistos += 1
            result := tool.execute(tool.data, `{"entity":"nada"}`)
            testing.expect(t, result.success)
            delete(result.output)
        case "remember":
            // Caminho de erro também precisa devolver string alocada.
            result := tool.execute(tool.data, `{`)
            testing.expect(t, !result.success)
            delete(result.error)
        }
    }
    testing.expect_value(t, vistos, 2)
}

// --- Argumentos das tools de memória ---
//
// `recall`, `trace`, `connect` e `remember` fazem `json.unmarshal` nos
// argumentos e nunca liberam as strings decodificadas. Com banco nulo as
// funções de memória devolvem vazio/erro: o que sobra no tracking é exatamente
// o vazamento dos argumentos.
@(test)
test_tools_de_memoria_liberam_argumentos :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig

	data := tools.Memory_Tool_Data{}

	recall := tools.recall_exec(&data, `{"query":"linguagem do projeto"}`)
	testing.expect(t, recall.success)
	agnt_ports.tool_result_destroy(&recall)

	trace := tools.trace_exec(&data, `{"entity":"Marjana"}`)
	testing.expect(t, trace.success)
	agnt_ports.tool_result_destroy(&trace)

	connect := tools.connect_exec(&data, `{"subject":"Marjana","predicate":"criou","object":"Agnt"}`)
	testing.expect(t, !connect.success)
	agnt_ports.tool_result_destroy(&connect)

	remember := tools.remember_exec(&data, `{"key":"linguagem","content":"Odin","category":"projeto"}`)
	testing.expect(t, !remember.success)
	agnt_ports.tool_result_destroy(&remember)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// --- Destruição das tools de memória ---
@(test)
test_memory_tools_destroy_libera_data_e_array :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	defer mem.tracking_allocator_destroy(&track)

	orig := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer context.allocator = orig

	mem_tools := tools.make_memory_tools(nil)
	testing.expect(t, len(mem_tools) > 0)

	tools.destroy_memory_tools(&mem_tools)
	testing.expect_value(t, len(mem_tools), 0)
	tools.destroy_memory_tools(&mem_tools)

	testing.expect_value(t, track.current_memory_allocated, i64(0))
	testing.expect_value(t, len(track.bad_free_array), 0)
}
