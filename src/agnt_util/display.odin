package agnt_util

// Marca que a resposta do turno já foi mostrada ao usuário em tempo real
// (streaming). O canal consome a marca para não reimprimir o mesmo texto.
//
// O agente é de thread única, então um sinalizador simples basta.
stream_displayed: bool

// Consome a marca. Retorna true se o texto já apareceu na tela.
take_stream_displayed :: proc() -> bool {
    if !stream_displayed do return false
    stream_displayed = false
    return true
}
