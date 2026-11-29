package agnt_core

import "../agnt_types"
import "core:os"
import "core:strings"
import "core:fmt"
import "core:time"

Memory_Category :: enum {
    Core,
    Daily,
    Conversation,
}

Memory_Entry :: struct {
    key:       string,
    content:   string,
    category:  Memory_Category,
    timestamp: time.Time,
}

Memory :: struct {
    entries: [dynamic]Memory_Entry,
    workspace_path: string,
}

memory_init :: proc(workspace: string) -> ^Memory {
    m := new(Memory)
    m.entries = make([dynamic]Memory_Entry)
    m.workspace_path = strings.clone(workspace)
    return m
}

memory_store :: proc(m: ^Memory, key: string, content: string, category: Memory_Category) {
    entry := Memory_Entry {
        key       = strings.clone(key),
        content   = strings.clone(content),
        category  = category,
        timestamp = time.now(),
    }
    append(&m.entries, entry)
}

// Recall busca entradas que contenham a query na chave ou no conteúdo (busca simples por enquanto)
memory_recall :: proc(m: ^Memory, query: string, limit: int = 5) -> [dynamic]Memory_Entry {
    results := make([dynamic]Memory_Entry)
    
    query_lower := strings.to_lower(query)
    defer delete(query_lower)

    for entry in m.entries {
        key_lower := strings.to_lower(entry.key)
        content_lower := strings.to_lower(entry.content)

        matched := strings.contains(key_lower, query_lower) || strings.contains(content_lower, query_lower)

        // Liberação imediata: `defer` dentro de `for` só roda no retorno, o que
        // segura todas as alocações do laço e pode liberar memória ainda em uso.
        delete(key_lower)
        delete(content_lower)

        if matched {
            append(&results, entry)
        }
        
        if len(results) >= limit do break
    }
    
    return results
}

memory_load_file :: proc(m: ^Memory, filename: string, category: Memory_Category) -> bool {
    path := strings.concatenate({m.workspace_path, "/", filename}, context.allocator)
    defer delete(path)

    data, ok := os.read_entire_file(path, context.allocator)
    if ok != nil {
        return false
    }
    defer delete(data)

    content := string(data)
    memory_store(m, filename, content, category)
    return true
}

memory_deinit :: proc(m: ^Memory) {
    if m == nil do return
    for entry in m.entries {
        delete(entry.key)
        delete(entry.content)
    }
    delete(m.entries)
    delete(m.workspace_path)
    free(m)
}
