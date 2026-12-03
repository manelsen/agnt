package agnt_core

import "core:fmt"
import "core:strings"
import "core:path/filepath"
import "core:time"

Memory_DB :: struct {
    handle: sqlite3_ptr,
    path:   string,
}

// Resultado de recall com dono. `delete` no array não libera as strings de
// cada entrada; use `memory_entries_destroy`.
Memory_Entries :: struct {
    items: [dynamic]Memory_Entry,
}

memory_entries_destroy :: proc(entries: ^Memory_Entries, allocator := context.allocator) {
    for entry in entries.items {
        if len(entry.key) > 0 do delete(entry.key, allocator)
        if len(entry.content) > 0 do delete(entry.content, allocator)
    }
    delete(entries.items)
    entries^ = {}
}

// Resultado de trace com dono. Cada relação é uma alocação própria.
Relation_List :: struct {
    items: [dynamic]string,
}

relations_destroy :: proc(relations: ^Relation_List, allocator := context.allocator) {
    for relation in relations.items do delete(relation, allocator)
    delete(relations.items)
    relations^ = {}
}

memory_db_init :: proc(workspace_path: string) -> (^Memory_DB, bool) {
    db_path, _ := filepath.join({workspace_path, "memory.db"}, context.allocator)
    
    db := new(Memory_DB)
    db.path = db_path

    db_path_cstr := strings.clone_to_cstring(db_path, context.allocator)
    defer delete(db_path_cstr)

    res := sqlite3_open(db_path_cstr, &db.handle)
    if res != OK {
        fmt.printf("[SQLite Error] Falha ao abrir banco: %s\n", sqlite3_errmsg(db.handle))
        if db.handle != nil do sqlite3_close(db.handle)
        delete(db.path)
        free(db)
        return nil, false
    }

    // Escrita concorrente (mais de um agente no mesmo workspace) passa a
    // esperar em vez de falhar na hora com "database is locked".
    sqlite3_busy_timeout(db.handle, 5000)

    // WAL permite um escritor e vários leitores simultâneos; `synchronous=NORMAL`
    // mantém durabilidade boa com custo menor de fsync.
    pragmas := "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"
    pragmas_cstr := strings.clone_to_cstring(pragmas, context.allocator)
    defer delete(pragmas_cstr)
    pragma_err: cstring
    if sqlite3_exec(db.handle, pragmas_cstr, nil, nil, &pragma_err) != OK {
        // Não é fatal: sem WAL o banco continua utilizável.
        fmt.printf("[Memory] Aviso: não foi possível ativar WAL: %s\n", pragma_err)
        if pragma_err != nil do sqlite3_free(pragma_err)
    }

    // Cria tabela de memória se não existir
    sql := `CREATE TABLE IF NOT EXISTS memory (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        key TEXT,
        content TEXT,
        category TEXT,
        timestamp INTEGER
    );
    CREATE TABLE IF NOT EXISTS relations (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        subject TEXT,
        predicate TEXT,
        object TEXT,
        timestamp INTEGER
    );`
    
    sql_cstr := strings.clone_to_cstring(sql, context.allocator)
    defer delete(sql_cstr)

    errmsg: cstring
    if sqlite3_exec(db.handle, sql_cstr, nil, nil, &errmsg) != OK {
        fmt.printf("[SQLite Error] Erro ao criar tabela: %s\n", errmsg)
        if errmsg != nil do sqlite3_free(errmsg)
        sqlite3_close(db.handle)
        delete(db.path)
        free(db)
        return nil, false
    }

    fmt.printf("[Memory] Banco de dados SQLite pronto em: %s\n", db_path)
    return db, true
}

// Procura o id da primeira linha de `table` onde `column` = `value`.
memory_find_id :: proc(db: ^Memory_DB, table, column, value: string, out_id: ^i64) -> bool {
    if db == nil || db.handle == nil do return false
    sql := fmt.tprintf("SELECT id FROM %s WHERE %s = ? LIMIT 1;", table, column)
    sql_cstr := strings.clone_to_cstring(sql, context.allocator)
    defer delete(sql_cstr)

    stmt: sqlite3_stmt_ptr
    if sqlite3_prepare_v2(db.handle, sql_cstr, -1, &stmt, nil) != OK do return false
    defer sqlite3_finalize(stmt)

    value_cstr := strings.clone_to_cstring(value)
    defer delete(value_cstr)
    sqlite3_bind_text(stmt, 1, value_cstr, -1, nil)

    if sqlite3_step(stmt) != ROW do return false
    out_id^ = sqlite3_column_int64(stmt, 0)
    return true
}

memory_db_store :: proc(db: ^Memory_DB, key, content, category: string) -> bool {
    // Banco indisponível (disco cheio, permissão, init falhou): o chamador
    // devolve erro ao modelo em vez de derrubar o processo.
    if db == nil || db.handle == nil do return false
    // Idempotente: mesma chave atualiza o fato em vez de duplicar.
    existing_id: i64
    if memory_find_id(db, "memory", "key", key, &existing_id) {
        sql := "UPDATE memory SET content = ?, category = ?, timestamp = ? WHERE id = ?;"
        stmt: sqlite3_stmt_ptr
        sql_cstr := strings.clone_to_cstring(sql, context.allocator)
        if sqlite3_prepare_v2(db.handle, sql_cstr, -1, &stmt, nil) != OK {
            delete(sql_cstr)
            return false
        }

        content_cstr := strings.clone_to_cstring(content)
        sqlite3_bind_text(stmt, 1, content_cstr, -1, nil)

        category_cstr := strings.clone_to_cstring(category)
        sqlite3_bind_text(stmt, 2, category_cstr, -1, nil)

        ts_str := fmt.tprintf("%d", time.now()._nsec)
        ts_cstr := strings.clone_to_cstring(ts_str)
        sqlite3_bind_text(stmt, 3, ts_cstr, -1, nil)
        sqlite3_bind_int64(stmt, 4, existing_id)

        ok := sqlite3_step(stmt) == DONE

        // `defer` dentro de `if` só roda no retorno da função: aqui a limpeza
        // precisa ser explícita.
        sqlite3_finalize(stmt)
        delete(sql_cstr)
        delete(content_cstr)
        delete(category_cstr)
        delete(ts_cstr)

        return ok
    }

    sql := "INSERT INTO memory (key, content, category, timestamp) VALUES (?, ?, ?, ?);"
    stmt: sqlite3_stmt_ptr
    
    sql_cstr := strings.clone_to_cstring(sql, context.allocator)
    defer delete(sql_cstr)
    if sqlite3_prepare_v2(db.handle, sql_cstr, -1, &stmt, nil) != OK {
        return false
    }
    defer sqlite3_finalize(stmt)

    key_cstr := strings.clone_to_cstring(key)
    defer delete(key_cstr)
    sqlite3_bind_text(stmt, 1, key_cstr, -1, nil)

    content_cstr := strings.clone_to_cstring(content)
    defer delete(content_cstr)
    sqlite3_bind_text(stmt, 2, content_cstr, -1, nil)

    category_cstr := strings.clone_to_cstring(category)
    defer delete(category_cstr)
    sqlite3_bind_text(stmt, 3, category_cstr, -1, nil)

    // timestamp em segundos
    ts_str := fmt.tprintf("%d", time.now()._nsec)
    ts_cstr := strings.clone_to_cstring(ts_str)
    defer delete(ts_cstr)
    sqlite3_bind_text(stmt, 4, ts_cstr, -1, nil)

    return sqlite3_step(stmt) == DONE
}

// --- Graph (Relações) ---

memory_db_connect :: proc(db: ^Memory_DB, subject, predicate, object: string) -> bool {
    if db == nil || db.handle == nil do return false
    // Relação idêntica já existente não é duplicada.
    stmt_dup: sqlite3_stmt_ptr
    sql_dup := "SELECT 1 FROM relations WHERE subject = ? AND predicate = ? AND object = ? LIMIT 1;"
    dup_cstr := strings.clone_to_cstring(sql_dup, context.allocator)
    defer delete(dup_cstr)
    if sqlite3_prepare_v2(db.handle, dup_cstr, -1, &stmt_dup, nil) == OK {
        s_cstr := strings.clone_to_cstring(subject)
        p_cstr := strings.clone_to_cstring(predicate)
        o_cstr := strings.clone_to_cstring(object)
        sqlite3_bind_text(stmt_dup, 1, s_cstr, -1, nil)
        sqlite3_bind_text(stmt_dup, 2, p_cstr, -1, nil)
        sqlite3_bind_text(stmt_dup, 3, o_cstr, -1, nil)
        already_exists := sqlite3_step(stmt_dup) == ROW

        sqlite3_finalize(stmt_dup)
        delete(s_cstr)
        delete(p_cstr)
        delete(o_cstr)

        if already_exists do return true // `dup_cstr` é liberado pelo defer
    }

    sql := "INSERT INTO relations (subject, predicate, object, timestamp) VALUES (?, ?, ?, ?);"
    stmt: sqlite3_stmt_ptr
    
    sql_cstr := strings.clone_to_cstring(sql, context.allocator)
    defer delete(sql_cstr)
    if sqlite3_prepare_v2(db.handle, sql_cstr, -1, &stmt, nil) != OK {
        return false
    }
    defer sqlite3_finalize(stmt)

    subject_cstr := strings.clone_to_cstring(subject)
    defer delete(subject_cstr)
    sqlite3_bind_text(stmt, 1, subject_cstr, -1, nil)

    predicate_cstr := strings.clone_to_cstring(predicate)
    defer delete(predicate_cstr)
    sqlite3_bind_text(stmt, 2, predicate_cstr, -1, nil)

    object_cstr := strings.clone_to_cstring(object)
    defer delete(object_cstr)
    sqlite3_bind_text(stmt, 3, object_cstr, -1, nil)

    ts_str := fmt.tprintf("%d", time.now()._nsec)
    ts_cstr := strings.clone_to_cstring(ts_str)
    defer delete(ts_cstr)
    sqlite3_bind_text(stmt, 4, ts_cstr, -1, nil)

    return sqlite3_step(stmt) == DONE
}

// Busca relações ligadas a uma entidade
memory_db_trace :: proc(db: ^Memory_DB, entity: string) -> Relation_List {
    results := Relation_List{ items = make([dynamic]string) }
    if db == nil || db.handle == nil do return results

    sql := "SELECT subject, predicate, object FROM relations WHERE subject LIKE ? OR object LIKE ? ORDER BY timestamp DESC LIMIT 10;"
    sql_cstr := strings.clone_to_cstring(sql, context.allocator)
    defer delete(sql_cstr)

    terms := query_terms(entity)
    defer {
        for t in terms do delete(t)
        delete(terms)
    }
    if len(terms) == 0 do return results

    for term in terms {
        stmt: sqlite3_stmt_ptr
        if sqlite3_prepare_v2(db.handle, sql_cstr, -1, &stmt, nil) != OK do continue

        pattern := fmt.aprintf("%%%s%%", term)
        pattern_cstr := strings.clone_to_cstring(pattern)
        delete(pattern)
        sqlite3_bind_text(stmt, 1, pattern_cstr, -1, nil)
        sqlite3_bind_text(stmt, 2, pattern_cstr, -1, nil)

        for sqlite3_step(stmt) == ROW && len(results.items) < 10 {
            s_ptr := sqlite3_column_text(stmt, 0)
            p_ptr := sqlite3_column_text(stmt, 1)
            o_ptr := sqlite3_column_text(stmt, 2)

            s_val := s_ptr != nil ? string(s_ptr) : "None"
            p_val := p_ptr != nil ? string(p_ptr) : "None"
            o_val := o_ptr != nil ? string(o_ptr) : "None"

            relation := fmt.aprintf("(%s) --[%s]--> (%s)", s_val, p_val, o_val)
            duplicate := false
            for existing in results.items {
                if existing == relation {
                    duplicate = true
                    break
                }
            }
            if duplicate {
                delete(relation)
                continue
            }
            append(&results.items, relation)
        }

        sqlite3_finalize(stmt)
        delete(pattern_cstr)
    }

    return results
}

// Palavras comuns ignoradas na busca por memória.
RECALL_STOPWORDS := []string{
    "que", "qual", "quais", "quando", "como", "para", "onde", "quem", "voce",
    "você", "sobre", "uma", "dos", "das", "por", "com", "tem", "the", "and",
    "what", "which", "minha", "meu", "sabe", "lembra", "lembrar", "isso",
}

@(private)
is_word_byte :: proc(c: u8) -> bool {
    return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c >= 0x80 || c == '_'
}

query_terms :: proc(query: string, limit := 6) -> [dynamic]string {
    terms := make([dynamic]string)
    i := 0
    for i < len(query) && len(terms) < limit {
        for i < len(query) && !is_word_byte(query[i]) do i += 1
        start := i
        for i < len(query) && is_word_byte(query[i]) do i += 1
        if i <= start do continue

        word := strings.to_lower(query[start:i])
        skip := len(word) < 3 || len(word) > 40
        if !skip {
            for sw in RECALL_STOPWORDS {
                if sw == word {
                    skip = true
                    break
                }
            }
        }
        if skip {
            delete(word)
        } else {
            append(&terms, word)
        }
    }
    return terms
}

memory_db_recall :: proc(db: ^Memory_DB, query: string) -> Memory_Entries {
    results := Memory_Entries{ items = make([dynamic]Memory_Entry) }
    if db == nil || db.handle == nil do return results

    sql := "SELECT key, content, category FROM memory WHERE content LIKE ? OR key LIKE ? ORDER BY timestamp DESC LIMIT 5;"
    sql_cstr := strings.clone_to_cstring(sql, context.allocator)
    defer delete(sql_cstr)

    terms := query_terms(query)
    defer {
        for t in terms do delete(t)
        delete(terms)
    }
    if len(terms) == 0 do return results

    for term in terms {
        stmt: sqlite3_stmt_ptr
        if sqlite3_prepare_v2(db.handle, sql_cstr, -1, &stmt, nil) != OK do continue

        pattern := fmt.aprintf("%%%s%%", term)
        pattern_cstr := strings.clone_to_cstring(pattern)
        delete(pattern)
        sqlite3_bind_text(stmt, 1, pattern_cstr, -1, nil)
        sqlite3_bind_text(stmt, 2, pattern_cstr, -1, nil)

        for sqlite3_step(stmt) == ROW && len(results.items) < 5 {
            key_ptr := sqlite3_column_text(stmt, 0)
            content_ptr := sqlite3_column_text(stmt, 1)

            key := key_ptr != nil ? string(key_ptr) : ""
            duplicate := false
            for existing in results.items {
                if existing.key == key {
                    duplicate = true
                    break
                }
            }
            if duplicate do continue

            entry: Memory_Entry
            entry.key = strings.clone(key)
            if content_ptr != nil do entry.content = strings.clone(string(content_ptr))
            entry.category = .Conversation // Padrão para recuperados do banco
            entry.timestamp = time.now()
            append(&results.items, entry)
        }

        sqlite3_finalize(stmt)
        delete(pattern_cstr)
    }

    return results
}

memory_db_close :: proc(db: ^Memory_DB) {
    if db != nil {
        // `wal_checkpoint(TRUNCATE)` antes do close: sem isto o `-wal` fica
        // com o conteúdo não consolidado e o próximo processo refaz o trabalho
        // (ou, pior, o arquivo sobra se o exit for sujo).
        _ = sqlite3_exec(db.handle, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        sqlite3_close(db.handle)
        delete(db.path)
        free(db)
    }
}

// Lista fatos e relações para o comando /memory do canal CLI.
memory_db_dump :: proc(db: ^Memory_DB, allocator := context.allocator) -> string {
    if db == nil || db.handle == nil do return strings.clone("Memória persistente indisponível.", allocator)

    sb := strings.builder_make(allocator)
    defer strings.builder_destroy(&sb)

    // Fatos
    strings.write_string(&sb, "Fatos aprendidos:\n")
    stmt: sqlite3_stmt_ptr
    sql_facts := "SELECT key, content, category FROM memory ORDER BY id DESC LIMIT 50;"
    sql_cstr := strings.clone_to_cstring(sql_facts, context.allocator)
    defer delete(sql_cstr)
    count := 0
    if sqlite3_prepare_v2(db.handle, sql_cstr, -1, &stmt, nil) == OK {
        for sqlite3_step(stmt) == ROW {
            key_ptr := sqlite3_column_text(stmt, 0)
            content_ptr := sqlite3_column_text(stmt, 1)
            cat_ptr := sqlite3_column_text(stmt, 2)
            key := key_ptr != nil ? string(key_ptr) : "(sem chave)"
            content := content_ptr != nil ? string(content_ptr) : ""
            cat := cat_ptr != nil ? string(cat_ptr) : ""
            fmt.sbprintf(&sb, "  - [%s] %s: %s\n", cat, key, content)
            count += 1
        }
        sqlite3_finalize(stmt)
    }
    if count == 0 do strings.write_string(&sb, "  (nenhum fato registrado)\n")

    // Relações
    strings.write_string(&sb, "\nRelações (grafo):\n")
    stmt2: sqlite3_stmt_ptr
    sql_rel := "SELECT subject, predicate, object FROM relations ORDER BY id DESC LIMIT 50;"
    sql2_cstr := strings.clone_to_cstring(sql_rel, context.allocator)
    defer delete(sql2_cstr)
    rcount := 0
    if sqlite3_prepare_v2(db.handle, sql2_cstr, -1, &stmt2, nil) == OK {
        for sqlite3_step(stmt2) == ROW {
            s_ptr := sqlite3_column_text(stmt2, 0)
            p_ptr := sqlite3_column_text(stmt2, 1)
            o_ptr := sqlite3_column_text(stmt2, 2)
            fmt.sbprintf(&sb, "  - (%s) --[%s]--> (%s)\n",
                s_ptr != nil ? string(s_ptr) : "?",
                p_ptr != nil ? string(p_ptr) : "?",
                o_ptr != nil ? string(o_ptr) : "?")
            rcount += 1
        }
        sqlite3_finalize(stmt2)
    }
    if rcount == 0 do strings.write_string(&sb, "  (nenhuma relação registrada)\n")

    return strings.clone(strings.to_string(sb), allocator)
}
