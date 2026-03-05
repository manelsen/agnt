package agnt_core

import "../agnt_types"
import "../agnt_ports"
import "core:fmt"
import "core:time"

Agent :: struct {
    session:  ^agnt_types.Session,
    provider: agnt_ports.Provider,
    channel:  agnt_ports.Channel,
}

agent_loop :: proc(a: ^Agent) {
    for {
        msg, ok := a.channel.poll(a.channel.data)
        if !ok {
            time.sleep(100 * time.Millisecond)
            continue
        }

        fmt.printf("[Core] Nova msg: %s\n", msg.content)
        append(&a.session.messages, msg)

        // Chamada direta do ponteiro de função no provider
        reply, success := a.provider.complete(a.provider.data, a.session)
        if success {
            fmt.printf("[Core] Resposta gerada: %s\n", reply.content)
            append(&a.session.messages, reply)
            a.channel.send(a.channel.data, reply)
        } else {
             fmt.println("[Core Error] Falha na resposta do LLM.")
        }
    }
}
