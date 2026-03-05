package agnt_core

import "../agnt_types"
import "../agnt_ports"
import "core:fmt"
import "core:time"
import "core:strings"

Agent :: struct {
    session:           ^agnt_types.Session,
    provider:          agnt_ports.Provider,
    channel:           agnt_ports.Channel,
    memory:            ^Memory,
    persistent_memory: ^Memory_DB, // SQLite
    tools:             [dynamic]agnt_ports.Tool,
    is_first_run:      bool,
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

        // Adiciona a mensagem do usuário à sessão
        append(&a.session.messages, msg)

        // Loop de processamento (incluindo possíveis chamadas de ferramentas)
        for {
            // Controle de mensagens temporárias para este ciclo
            temp_msgs_count := 0

            // 0. Meta-Instrução de Memória (Sempre presente)
            memory_meta := agnt_types.Message {
                role = .System,
                content = "DIRETRIZ DE MEMÓRIA: Seja proativo. Sempre que aprender um fato novo, importante ou uma preferência do usuário durante a conversa, use a ferramenta 'remember' para salvá-lo. Não peça permissão para lembrar, apenas faça se o fato for relevante para o futuro.",
                timestamp = time.now(),
            }
            append(&a.session.messages, memory_meta)
            temp_msgs_count += 1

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
                    append(&a.session.messages, bootstrap_instr)
                    temp_msgs_count += 1
                }
            }

            // 2. Busca fatos relevantes na memória (MD e SQLite)
            last_msg := a.session.messages[len(a.session.messages)-1]
            if last_msg.role == .User {
                // Combina memória volátil (.md) com persistente (SQLite)
                mem_results := memory_recall(a.memory, last_msg.content, 3)
                defer delete(mem_results)

                db_results := memory_db_recall(a.persistent_memory, last_msg.content)
                defer delete(db_results)

                if len(mem_results) > 0 || len(db_results) > 0 {
                    context_msg_buf := strings.builder_make(context.allocator)
                    defer strings.builder_destroy(&context_msg_buf)

                    strings.write_string(&context_msg_buf, "Contexto relevante da memória:\n")
                    for entry in mem_results {
                        fmt.sbprintf(&context_msg_buf, "- [Static] %s: %s\n", entry.key, entry.content)
                    }
                    for entry in db_results {
                        fmt.sbprintf(&context_msg_buf, "- [Learned] %s: %s\n", entry.key, entry.content)
                    }

                    system_context := agnt_types.Message {
                        role = .System,
                        content = strings.to_string(context_msg_buf),
                        timestamp = time.now(),
                    }
                    append(&a.session.messages, system_context)
                    temp_msgs_count += 1
                }
            }
            // 3. Solicita resposta do LLM
            reply, success := a.provider.complete(a.provider.data, a.session, a.tools[:])

            // 4. Limpa mensagens temporárias deste turno
            for i := 0; i < temp_msgs_count; i += 1 {
                ordered_remove(&a.session.messages, len(a.session.messages) - 2 - i) // Remove as mensagens injetadas antes da última
            }

            if !success {
                fmt.println("[Core Error] Falha na resposta do LLM.")
                break
            }

            // 5. Verifica se há Tool Calls
            if len(reply.tool_calls) > 0 {
                fmt.printf("[Core] IA solicitou %d tool calls.\n", len(reply.tool_calls))
                append(&a.session.messages, reply)

                for tc in reply.tool_calls {
                    fmt.printf("[Core] Executando tool: %s(%s)\n", tc.function.name, tc.function.arguments)

                    tool_found := false
                    for t in a.tools {
                        if t.name == tc.function.name {
                            result := t.execute(t.data, tc.function.arguments)

                            // Cria mensagem de resposta da tool
                            tool_msg := agnt_types.Message {
                                role = .Tool,
                                content = result.success ? result.output : result.error,
                                tool_call_id = tc.id,
                                timestamp = time.now(),
                            }
                            append(&a.session.messages, tool_msg)
                            tool_found = true
                            break
                        }
                    }

                    if !tool_found {
                        append(&a.session.messages, agnt_types.Message {
                            role = .Tool,
                            content = "Erro: Ferramenta não encontrada.",
                            tool_call_id = tc.id,
                            timestamp = time.now(),
                        })
                    }
                }
                // Continua no loop para enviar os resultados de volta ao LLM
                continue
            }

            // 6. Resposta final sem ferramentas
            fmt.printf("[Core] Resposta gerada: %s\n", reply.content)
            append(&a.session.messages, reply)
            a.channel.send(a.channel.data, reply)
            break
        }
    }
}
