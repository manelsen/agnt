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

    res := sqlite3_open(strings.clone_to_cstring(db_path), &db.handle)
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
    
    if sqlite3_prepare_v2(db.handle, strings.clone_to_cstring(sql), -1, &stmt, nil) != OK {
        return false
    }
    defer sqlite3_finalize(stmt)

    sqlite3_bind_text(stmt, 1, strings.clone_to_cstring(key), -1, nil)
    sqlite3_bind_text(stmt, 2, strings.clone_to_cstring(content), -1, nil)
    sqlite3_bind_text(stmt, 3, strings.clone_to_cstring(category), -1, nil)
    // timestamp em segundos
    sqlite3_bind_text(stmt, 4, strings.clone_to_cstring(fmt.tprintf("%d", time.now()._nsec)), -1, nil)

    return sqlite3_step(stmt) == DONE
}

// --- Graph (Relações) ---

memory_db_connect :: proc(db: ^Memory_DB, subject, predicate, object: string) -> bool {
    sql := "INSERT INTO relations (subject, predicate, object, timestamp) VALUES (?, ?, ?, ?);"
    stmt: sqlite3_stmt_ptr
    
    if sqlite3_prepare_v2(db.handle, strings.clone_to_cstring(sql), -1, &stmt, nil) != OK {
        return false
    }
    defer sqlite3_finalize(stmt)

    sqlite3_bind_text(stmt, 1, strings.clone_to_cstring(subject), -1, nil)
    sqlite3_bind_text(stmt, 2, strings.clone_to_cstring(predicate), -1, nil)
    sqlite3_bind_text(stmt, 3, strings.clone_to_cstring(object), -1, nil)
    sqlite3_bind_text(stmt, 4, strings.clone_to_cstring(fmt.tprintf("%d", time.now()._nsec)), -1, nil)

    return sqlite3_step(stmt) == DONE
}

// Busca relações ligadas a uma entidade
memory_db_trace :: proc(db: ^Memory_DB, entity: string) -> [dynamic]string {
    results := make([dynamic]string)
    
    // Busca onde a entidade é sujeito OU objeto
    sql := "SELECT subject, predicate, object FROM relations WHERE subject LIKE ? OR object LIKE ? ORDER BY timestamp DESC LIMIT 10;"
    stmt: sqlite3_stmt_ptr
    
    if sqlite3_prepare_v2(db.handle, strings.clone_to_cstring(sql), -1, &stmt, nil) != OK {
        return results
    }
    defer sqlite3_finalize(stmt)

    pattern := fmt.tprintf("%%%s%%", entity)
    pattern_cstr := strings.clone_to_cstring(pattern)
    
    sqlite3_bind_text(stmt, 1, pattern_cstr, -1, nil)
    sqlite3_bind_text(stmt, 2, pattern_cstr, -1, nil)

    for sqlite3_step(stmt) == ROW {
        s := string(sqlite3_column_text(stmt, 0))
        p := string(sqlite3_column_text(stmt, 1))
        o := string(sqlite3_column_text(stmt, 2))
        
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
    
    if sqlite3_prepare_v2(db.handle, strings.clone_to_cstring(sql), -1, &stmt, nil) != OK {
        return results
    }
    defer sqlite3_finalize(stmt)

    pattern := fmt.tprintf("%%%s%%", query)
    pattern_cstr := strings.clone_to_cstring(pattern)
    
    sqlite3_bind_text(stmt, 1, pattern_cstr, -1, nil)
    sqlite3_bind_text(stmt, 2, pattern_cstr, -1, nil)

    for sqlite3_step(stmt) == ROW {
        entry: Memory_Entry
        entry.key = strings.clone(string(sqlite3_column_text(stmt, 0)))
        entry.content = strings.clone(string(sqlite3_column_text(stmt, 1)))
        // entry.category = ... (enum mapping)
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
