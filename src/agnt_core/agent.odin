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
    is_first_run: bool,
}

agent_loop :: proc(a: ^Agent) {
    if a.is_first_run {
        fmt.println("[Core] Modo Bootstrap Ativado! (Arquivo BOOTSTRAP.md detectado)")
    }

    for {
        msg, ok := a.channel.poll(a.channel.data)
        if !ok {
            time.sleep(500 * time.Millisecond)
            continue
        }

        fmt.printf("[Core] Nova msg: %s\n", msg.content)

        // --- Injeção de Instruções de Bootstrap ---
        if a.is_first_run {
            bootstrap_content := ""
            for entry in a.memory.entries {
                if entry.key == "BOOTSTRAP.md" {
                    bootstrap_content = entry.content
                    break
                }
            }

            if len(bootstrap_content) > 0 {
                bootstrap_instr := agnt_types.Message {
                    role = .System,
                    content = fmt.tprintf("INSTRUÇÕES DE PRIMEIRO ACESSO (BOOTSTRAP):\n\n%s\n\nSiga estas instruções rigorosamente para configurar sua identidade.", bootstrap_content),
                    timestamp = time.now(),
                }
                append(&a.session.messages, bootstrap_instr)
                defer pop(&a.session.messages)
            }
        }

        // --- Memória e Contexto Normal ---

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
