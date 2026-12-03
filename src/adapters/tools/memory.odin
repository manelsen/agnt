package tools

import "../../agnt_ports"
import "../../agnt_core"
import "../../agnt_util"
import "core:fmt"
import "core:strings"

Memory_Tool_Data :: struct {
    db: ^agnt_core.Memory_DB,
}

// --- Remember (Fixar um fato) ---
remember_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Memory_Tool_Data)self
    
    args := agnt_util.args_parse(args_json)
    defer agnt_util.args_destroy(&args)
    if !args.ok {
        return {false, "", strings.clone("Argumentos inválidos")}
    }
    key := agnt_util.args_string(&args, "key")
    content := agnt_util.args_string(&args, "content")
    category := agnt_util.args_string(&args, "category")

    success := agnt_core.memory_db_store(data.db, key, content, category)
    if !success {
        return {false, "", strings.clone("Falha ao gravar no banco de dados")}
    }

    return {true, strings.clone(fmt.tprintf("Fato fixado com sucesso: %s", key)), ""}
}

// --- Recall (Puxar fatos) ---
recall_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Memory_Tool_Data)self
    
    args := agnt_util.args_parse(args_json)
    defer agnt_util.args_destroy(&args)
    if !args.ok {
        return {false, "", strings.clone("Argumentos inválidos")}
    }
    query := agnt_util.args_string(&args, "query")

    results := agnt_core.memory_db_recall(data.db, query)
    defer agnt_core.memory_entries_destroy(&results)

    if len(results.items) == 0 {
        return {true, strings.clone("Nenhum fato relevante encontrado para esta query."), ""}
    }

    sb := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&sb)

    for entry in results.items {
        fmt.sbprintf(&sb, "- %s: %s\n", entry.key, entry.content)
    }

    return {true, strings.clone(strings.to_string(sb)), ""}
}

// --- Connect (Criar relação no grafo) ---
connect_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Memory_Tool_Data)self
    
    args := agnt_util.args_parse(args_json)
    defer agnt_util.args_destroy(&args)
    if !args.ok {
        return {false, "", strings.clone("Argumentos inválidos")}
    }
    subject := agnt_util.args_string(&args, "subject")
    predicate := agnt_util.args_string(&args, "predicate")
    object := agnt_util.args_string(&args, "object")

    success := agnt_core.memory_db_connect(data.db, subject, predicate, object)
    if !success {
        return {false, "", strings.clone("Falha ao criar conexão no grafo")}
    }

    return {true, strings.clone(fmt.tprintf("Conexão criada: (%s) --[%s]--> (%s)", subject, predicate, object)), ""}
}

// --- Trace (Explorar grafo) ---
trace_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Memory_Tool_Data)self
    
    args := agnt_util.args_parse(args_json)
    defer agnt_util.args_destroy(&args)
    if !args.ok {
        return {false, "", strings.clone("Argumentos inválidos")}
    }
    entity := agnt_util.args_string(&args, "entity")

    results := agnt_core.memory_db_trace(data.db, entity)
    defer agnt_core.relations_destroy(&results)

    if len(results.items) == 0 {
        return {true, strings.clone("Nenhuma relação encontrada para esta entidade."), ""}
    }

    sb := strings.builder_make(context.allocator)
    defer strings.builder_destroy(&sb)

    for r in results.items {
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
        resource = "db",
        description = "Busca fatos específicos na memória persistente.",
        parameters_json = `{"type": "object", "properties": {"query": {"type": "string", "description": "Busca"}}, "required": ["query"]}`,
        execute = recall_exec,
    })

    return tools
}

// O `db` é emprestado (não é dono); o destrutor libera só o `Memory_Tool_Data`
// compartilhado e o array.
destroy_memory_tools :: proc(tools: ^[dynamic]agnt_ports.Tool) {
    if tools == nil do return
    if len(tools^) > 0 {
        if data := cast(^Memory_Tool_Data)tools[0].data; data != nil {
            free(data)
        }
    }
    delete(tools^)
    tools^ = nil
}
