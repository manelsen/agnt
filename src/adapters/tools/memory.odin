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

    return {true, fmt.tprintf("Fato fixado com sucesso: %s", args.key), ""}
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

    return {true, strings.to_string(sb), ""}
}

make_memory_tools :: proc(db: ^agnt_core.Memory_DB) -> [dynamic]agnt_ports.Tool {
    tools := make([dynamic]agnt_ports.Tool)
    
    data := new(Memory_Tool_Data)
    data.db = db

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "remember",
        description = "Fixa um fato importante na sua memória persistente para nunca esquecer.",
        parameters_json = `{"type": "object", "properties": {"key": {"type": "string", "description": "Resumo curto do fato"}, "content": {"type": "string", "description": "O fato detalhado"}, "category": {"type": "string", "description": "Categoria (ex: user_pref, fact, work)"}}, "required": ["key", "content"]}`,
        execute = remember_exec,
    })

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "recall",
        description = "Busca fatos específicos na sua memória persistente usando palavras-chave.",
        parameters_json = `{"type": "object", "properties": {"query": {"type": "string", "description": "Termo de busca"}}, "required": ["query"]}`,
        execute = recall_exec,
    })

    return tools
}
