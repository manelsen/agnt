package agnt_ports

import "../agnt_types"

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
