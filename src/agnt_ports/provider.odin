package agnt_ports

import "../agnt_types"

Provider :: struct {
    data: rawptr,
    complete: proc(self: rawptr, session: ^agnt_types.Session, tools: []Tool, extra_system: []agnt_types.Message) -> (agnt_types.Message, bool),
    // Motivo da última falha, para mensagens de erro úteis ao usuário.
    last_error: proc(self: rawptr) -> string,
    // Dica curta mostrada antes da resposta ("pensando..."). Opcional.
    status_hint: proc(self: rawptr),
}
