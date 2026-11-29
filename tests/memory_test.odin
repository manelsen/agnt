package tests

import "core:testing"
import "core:strings"
import "core:fmt"
import "core:os"

import core "../src/agnt_core"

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
    defer {
        for r in results {
            delete(r.key)
            delete(r.content)
        }
        delete(results)
    }

    testing.expect(t, len(results) >= 1, "recall deveria encontrar o fato")
    found := false
    for r in results {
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
    defer {
        for r in results {
            delete(r.key)
            delete(r.content)
        }
        delete(results)
    }
    testing.expect_value(t, len(results), 0)

    // Consulta só com stopwords não deve varrer o banco.
    empty := core.memory_db_recall(db, "qual é o que?")
    defer delete(empty)
    testing.expect_value(t, len(empty), 0)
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
    defer {
        for r in rels do delete(r)
        delete(rels)
    }
    testing.expect_value(t, len(rels), 1)
    if len(rels) == 1 {
        testing.expect_value(t, rels[0], "(Marjana) --[criou]--> (Agnt)")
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
