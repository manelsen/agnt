package agnt_ports

import "../agnt_types"

// Uma linha de progresso já resumida pelo agente. `summary` é texto curto e
// redigido; não carrega a saída bruta da tool.
Tool_Progress_Line :: struct {
    tool:    string,
    success: bool,
    summary: string,
}

// Atualização de progresso de um turno. `lines` contém todas as linhas do
// turno; cada canal decide o que exibir (o Telegram usa as últimas 10).
// As strings são emprestadas e só valem durante a chamada.
Tool_Progress :: struct {
    round:      int,
    max_rounds: int,
    total:      int,
    lines:      []Tool_Progress_Line,
    done:       bool,
}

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
    // Opcional: atualiza o progresso do turno no canal. Canais que não
    // implementam deixam nil.
    progress: proc(self: rawptr, update: Tool_Progress) -> bool,
    // Opcional: liga/desliga o progresso. Devolve true se o canal suporta.
    set_progress: proc(self: rawptr, enabled: bool) -> bool,
}
