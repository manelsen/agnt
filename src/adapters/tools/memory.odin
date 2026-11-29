package tools

import "../../agnt_ports"
import "../../agnt_core"
import "core:fmt"
import "core:encoding/json"
import "core:strings"

Memory_Tool_Data :: struct {
    db: ^agnt_core.Memory_DB,
}

// --- Remember (Fixar um fato) ---
remember_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Memory_Tool_Data)self
    
    Args :: struct { key: string, content: string, category: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Argumentos inválidos"}
    }

    success := agnt_core.memory_db_store(data.db, args.key, args.content, args.category)
    if !success {
        return {false, "", "Falha ao gravar no banco de dados"}
    }

    return {true, strings.clone(fmt.tprintf("Fato fixado com sucesso: %s", args.key)), ""}
}

// --- Recall (Puxar fatos) ---
recall_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Memory_Tool_Data)self
    
    Args :: struct { query: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Argumentos inválidos"}
    }

    results := agnt_core.memory_db_recall(data.db, args.query)
    defer delete(results)

    if len(results) == 0 {
        return {true, "Nenhum fato relevante encontrado para esta query.", ""}
    }

    sb := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&sb)

    for entry in results {
        fmt.sbprintf(&sb, "- %s: %s\n", entry.key, entry.content)
    }

    return {true, strings.clone(strings.to_string(sb)), ""}
}

// --- Connect (Criar relação no grafo) ---
connect_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Memory_Tool_Data)self
    
    Args :: struct { subject: string, predicate: string, object: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Argumentos inválidos"}
    }

    success := agnt_core.memory_db_connect(data.db, args.subject, args.predicate, args.object)
    if !success {
        return {false, "", "Falha ao criar conexão no grafo"}
    }

    return {true, strings.clone(fmt.tprintf("Conexão criada: (%s) --[%s]--> (%s)", args.subject, args.predicate, args.object)), ""}
}

// --- Trace (Explorar grafo) ---
trace_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Memory_Tool_Data)self
    
    Args :: struct { entity: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Argumentos inválidos"}
    }

    results := agnt_core.memory_db_trace(data.db, args.entity)
    defer delete(results)

    if len(results) == 0 {
        return {true, "Nenhuma relação encontrada para esta entidade.", ""}
    }

    sb := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&sb)

    for r in results {
        fmt.sbprintf(&sb, "- %s\n", r)
    }

    return {true, strings.clone(strings.to_string(sb)), ""}
}

make_memory_tools :: proc(db: ^agnt_core.Memory_DB) -> [dynamic]agnt_ports.Tool {
    tools := make([dynamic]agnt_ports.Tool)
    
    data := new(Memory_Tool_Data)
    data.db = db

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "remember",
                resource = "db",
        description = "Fixa um fato importante na sua memória persistente.",
        parameters_json = `{"type": "object", "properties": {"key": {"type": "string", "description": "Resumo"}, "content": {"type": "string", "description": "Fato"}, "category": {"type": "string", "description": "Categoria"}}, "required": ["key", "content"]}`,
        execute = remember_exec,
    })

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "connect",
                resource = "db",
        description = "Cria uma relação semântica (grafo) entre duas entidades. Ex: (Marjana) --[é uma]--> (Agente).",
        parameters_json = `{"type": "object", "properties": {"subject": {"type": "string", "description": "Sujeito"}, "predicate": {"type": "string", "description": "Relação/Verbo"}, "object": {"type": "string", "description": "Objeto"}}, "required": ["subject", "predicate", "object"]}`,
        execute = connect_exec,
    })

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "trace",
        description = "Explora as conexões de uma entidade no seu mapa mental (grafo).",
        parameters_json = `{"type": "object", "properties": {"entity": {"type": "string", "description": "Entidade para rastrear"}}, "required": ["entity"]}`,
        execute = trace_exec,
    })

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "recall",
        description = "Busca fatos específicos na memória persistente.",
        parameters_json = `{"type": "object", "properties": {"query": {"type": "string", "description": "Busca"}}, "required": ["query"]}`,
        execute = recall_exec,
    })

    return tools
}
