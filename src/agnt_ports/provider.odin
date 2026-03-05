package agnt_ports

import "../agnt_types"

Provider :: struct {
    data: rawptr,
    complete: proc(self: rawptr, session: ^agnt_types.Session, tools: []Tool) -> (agnt_types.Message, bool),
}
