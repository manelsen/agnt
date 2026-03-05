package agnt_core

import "../agnt_types"
import "../agnt_ports"
import "core:fmt"
import "core:time"
import "core:strings"

Agent :: struct {
    session:  ^agnt_types.Session,
    provider: agnt_ports.Provider,
    channel:  agnt_ports.Channel,
    memory:   ^Memory,
}

agent_loop :: proc(a: ^Agent) {
    for {
        msg, ok := a.channel.poll(a.channel.data)
        if !ok {
            time.sleep(500 * time.Millisecond)
            continue
        }

        fmt.printf("[Core] Nova msg: %s\n", msg.content)

        // --- Memória e Contexto ---
        // 1. Busca fatos relevantes na memória Core e Daily
        results := memory_recall(a.memory, msg.content, 3)
        defer delete(results)

        if len(results) > 0 {
            fmt.printf("[Core] Encontrados %d fatos relevantes na memória.\n", len(results))

            // Adiciona contexto à sessão (isso poderia ser refinado)
            context_msg := strings.builder_make(context.allocator)
            defer strings.builder_destroy(&context_msg)

            strings.write_string(&context_msg, "Contexto relevante da memória:\n")
            for entry in results {
                fmt.sbprintf(&context_msg, "- %s: %s\n", entry.key, entry.content)
            }

            // Injeta uma mensagem de sistema temporária para o LLM
            system_context := agnt_types.Message {
                role = .System,
                content = strings.to_string(context_msg),
                timestamp = time.now(),
            }
            append(&a.session.messages, system_context)
            defer {
                // Remove a mensagem de contexto para não poluir o histórico persistente
                // (opcional, dependendo de como queremos manter a memória de curto prazo)
                pop(&a.session.messages)
            }
        }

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
