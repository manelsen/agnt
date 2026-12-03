package agnt_ports


// Resultado de uma tool.
//
// CONTRATO DE MEMÓRIA: `output` e `error` são mutuamente exclusivos (no máximo
// um não vazio) e, quando não vazios, são alocações de heap cujo dono passa a
// ser o chamador — o runner/agente libera com `delete` depois de copiar o texto
// para a sessão. Por isso uma tool NÃO pode devolver literal: `delete` em
// memória estática derruba o processo (`__libc_free` + SIGSEGV). Use
// `strings.clone`, `fmt.aprintf` ou um builder clonado.
Tool_Result :: struct {
    success: bool,
    output:  string,
    error:   string,
}

Tool :: struct {
    data:            rawptr,
    name:            string,
    description:     string,
    parameters_json: string, // JSON Schema
    execute:         proc(self: rawptr, args_json: string) -> Tool_Result,
    // Recurso exclusivo da tool. Tools com a mesma chave nunca rodam ao mesmo
    // tempo (ex.: "db" para o banco, "workspace" para escrita em disco);
    // tools sem chave ("") podem rodar em paralelo com qualquer outra.
    resource:        string,
}

// Libera as strings alocadas de um resultado e zera a struct.
//
// O chamador copia o texto escolhido para a sessão antes de chamar isto.
tool_result_destroy :: proc(r: ^Tool_Result) {
    if len(r.output) > 0 do delete(r.output)
    if len(r.error) > 0 do delete(r.error)
    r^ = {}
}
