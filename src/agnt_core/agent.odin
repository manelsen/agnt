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
        
        // Comando especial para retornar ao modo bootstrap
        if strings.has_prefix(msg.content, "/bootstrap") {
            a.is_first_run = true
            fmt.println("[Core] Modo Bootstrap reativado manualmente pelo usuário.")
            a.channel.send(a.channel.data, agnt_types.Message{
                role = .Assistant,
                content = "Comando recebido. Modo Bootstrap reativado! Como posso ajudar na configuração da minha identidade?",
                timestamp = time.now(),
            })
            continue
        }

        // Controle de mensagens temporárias para este ciclo
        temp_msgs_count := 0

        // 1. Injeção de Instruções de Bootstrap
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
                    content = fmt.tprintf("REGRAS DE IDENTIDADE (BOOTSTRAP):\n\n%s\n\nSiga estas instruções para descobrir quem você é.", bootstrap_content),
                    timestamp = time.now(),
                }
                // Prepend ou Append? Se for a primeira mensagem, Prepend é melhor.
                // Por simplicidade e histórico, vamos de append no início do ciclo.
                append(&a.session.messages, bootstrap_instr)
                temp_msgs_count += 1
            }
        }

        // 2. Busca fatos relevantes na memória e injeta contexto
        results := memory_recall(a.memory, msg.content, 3)
        defer delete(results)

        if len(results) > 0 {
            context_msg_buf := strings.builder_make(context.allocator)
            defer strings.builder_destroy(&context_msg_buf)

            strings.write_string(&context_msg_buf, "Contexto relevante da memória:\n")
            for entry in results {
                fmt.sbprintf(&context_msg_buf, "- %s: %s\n", entry.key, entry.content)
            }

            system_context := agnt_types.Message {
                role = .System,
                content = strings.to_string(context_msg_buf),
                timestamp = time.now(),
            }
            append(&a.session.messages, system_context)
            temp_msgs_count += 1
        }

        // 3. Adiciona a mensagem do usuário
        append(&a.session.messages, msg)

        // 4. Solicita resposta do LLM
        reply, success := a.provider.complete(a.provider.data, a.session)

        // 5. Remove as mensagens temporárias (Bootstrap e Contexto) ANTES de processar a resposta
        // Fazemos isso para que o histórico persistente contenha apenas conversa real
        for i := 0; i < temp_msgs_count; i += 1 {
            // Remove as mensagens que inserimos nos passos 1 e 2
            // Elas estão nas posições 0 até temp_msgs_count-1
            ordered_remove(&a.session.messages, 0)
        }

        if success {
            fmt.printf("[Core] Resposta gerada: %s\n", reply.content)
            append(&a.session.messages, reply)
            a.channel.send(a.channel.data, reply)
        } else {
             fmt.println("[Core Error] Falha na resposta do LLM.")
        }
    }
}

