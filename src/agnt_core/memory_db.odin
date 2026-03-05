package agnt_core

import "core:fmt"
import "core:strings"
import "core:path/filepath"
import "core:os"
import "core:time"

Memory_DB :: struct {
    handle: sqlite3_ptr,
    path:   string,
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
        return nil, false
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
        return nil, false
    }

    fmt.printf("[Memory] Banco de dados SQLite pronto em: %s\n", db_path)
    return db, true
}

memory_db_store :: proc(db: ^Memory_DB, key, content, category: string) -> bool {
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
memory_db_trace :: proc(db: ^Memory_DB, entity: string) -> [dynamic]string {
    results := make([dynamic]string)
    
    // Busca onde a entidade é sujeito OU objeto
    sql := "SELECT subject, predicate, object FROM relations WHERE subject LIKE ? OR object LIKE ? ORDER BY timestamp DESC LIMIT 10;"
    stmt: sqlite3_stmt_ptr
    
    sql_cstr := strings.clone_to_cstring(sql, context.allocator)
    defer delete(sql_cstr)
    if sqlite3_prepare_v2(db.handle, sql_cstr, -1, &stmt, nil) != OK {
        return results
    }
    defer sqlite3_finalize(stmt)

    pattern := fmt.tprintf("%%%s%%", entity)
    pattern_cstr := strings.clone_to_cstring(pattern)
    defer delete(pattern_cstr)
    
    sqlite3_bind_text(stmt, 1, pattern_cstr, -1, nil)
    sqlite3_bind_text(stmt, 2, pattern_cstr, -1, nil)

    for sqlite3_step(stmt) == ROW {
        s_ptr := sqlite3_column_text(stmt, 0)
        p_ptr := sqlite3_column_text(stmt, 1)
        o_ptr := sqlite3_column_text(stmt, 2)
        
        s := s_ptr != nil ? string(s_ptr) : "None"
        p := p_ptr != nil ? string(p_ptr) : "None"
        o := o_ptr != nil ? string(o_ptr) : "None"
        
        relation := fmt.tprintf("(%s) --[%s]--> (%s)", s, p, o)
        append(&results, strings.clone(relation))
    }

    return results
}

memory_db_recall :: proc(db: ^Memory_DB, query: string) -> [dynamic]Memory_Entry {
    results := make([dynamic]Memory_Entry)
    
    // Busca simples por LIKE no conteúdo ou chave
    sql := "SELECT key, content, category FROM memory WHERE content LIKE ? OR key LIKE ? ORDER BY timestamp DESC LIMIT 5;"
    stmt: sqlite3_stmt_ptr
    
    sql_cstr := strings.clone_to_cstring(sql, context.allocator)
    defer delete(sql_cstr)
    if sqlite3_prepare_v2(db.handle, sql_cstr, -1, &stmt, nil) != OK {
        return results
    }
    defer sqlite3_finalize(stmt)

    pattern := fmt.tprintf("%%%s%%", query)
    pattern_cstr := strings.clone_to_cstring(pattern)
    defer delete(pattern_cstr)
    
    sqlite3_bind_text(stmt, 1, pattern_cstr, -1, nil)
    sqlite3_bind_text(stmt, 2, pattern_cstr, -1, nil)

    for sqlite3_step(stmt) == ROW {
        key_ptr := sqlite3_column_text(stmt, 0)
        content_ptr := sqlite3_column_text(stmt, 1)

        entry: Memory_Entry
        if key_ptr != nil {
            entry.key = strings.clone(string(key_ptr))
        }
        if content_ptr != nil {
            entry.content = strings.clone(string(content_ptr))
        }
        entry.category = .Conversation // Padrão para recuperados do banco
        entry.timestamp = time.now()
        append(&results, entry)
    }

    return results
}

memory_db_close :: proc(db: ^Memory_DB) {
    if db != nil {
        sqlite3_close(db.handle)
        delete(db.path)
        free(db)
    }
}
