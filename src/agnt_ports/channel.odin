package agnt_ports

import "../agnt_types"

Channel :: struct {
    data: rawptr,
    // Empresta a mensagem: o canal lê os campos durante a chamada e não
    // guarda nem libera nenhuma string. O chamador continua dono e destrói
    // depois do envio (ou transfere a posse para a sessão).
    send: proc(self: rawptr, msg: agnt_types.Message) -> bool,
    // Devolve uma mensagem com as strings alocadas; a posse passa ao chamador.
    poll: proc(self: rawptr) -> (agnt_types.Message, bool),
    // Opcional: indica que o canal foi fechado e o loop deve terminar.
    is_closed: proc(self: rawptr) -> bool,
}
