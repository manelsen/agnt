package agnt_ports

import "../agnt_types"

Channel :: struct {
    data: rawptr,
    send: proc(self: rawptr, msg: agnt_types.Message) -> bool,
    poll: proc(self: rawptr) -> (agnt_types.Message, bool),
    // Opcional: indica que o canal foi fechado e o loop deve terminar.
    is_closed: proc(self: rawptr) -> bool,
}
