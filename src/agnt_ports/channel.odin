package agnt_ports

import "../agnt_types"

Channel :: struct {
    data: rawptr,
    send: proc(self: rawptr, msg: agnt_types.Message) -> bool,
    poll: proc(self: rawptr) -> (agnt_types.Message, bool),
}
