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
                tool_calls = make([dynamic]agnt_types.Tool_Call),
            })
            continue
        }

        // Adiciona a mensagem do usuário à sessão
        fmt.println("[Debug Agent] Adicionando msg à sessão...")
        append(&a.session.messages, msg)

        // Loop de processamento (incluindo possíveis chamadas de ferramentas)
        for {
            // 1. Prepara mensagens de sistema temporárias
            fmt.println("[Debug Agent] Criando extra_system dynamic array...")
            extra_system := make([dynamic]agnt_types.Message, context.allocator)
            defer {
                fmt.println("[Debug Agent] Limpando extra_system...")
                for m in extra_system {
                    delete(m.content)
                    delete(m.tool_calls)
                }
                delete(extra_system)
            }

            // 0. Meta-Instrução de Memória
            fmt.println("[Debug Agent] Adicionando memory_meta...")
            append(&extra_system, agnt_types.Message {
                role = .System,
                content = strings.clone("DIRETRIZ DE MEMÓRIA: Seja proativo. Sempre que aprender um fato novo, use 'remember'. Sempre que identificar uma relação entre entidades (pessoas, lugares, conceitos), use 'connect' para mapear seu mapa mental. Não peça permissão."),
                timestamp = time.now(),
                tool_calls = make([dynamic]agnt_types.Tool_Call),
            })

            // 1. Injeção de Instruções de Bootstrap
            if a.is_first_run {
                fmt.println("[Debug Agent] Gerando bootstrap context...")
                bootstrap_buf := strings.builder_make(context.allocator)
                defer strings.builder_destroy(&bootstrap_buf)

                strings.write_string(&bootstrap_buf, "INSTRUÇÕES DE IDENTIDADE E CAPACIDADES:\n")
                for entry in a.memory.entries {
                    if entry.category == .Core {
                        fmt.sbprintf(&bootstrap_buf, "--- %s ---\n%s\n", entry.key, entry.content)
                    }
                }

                append(&extra_system, agnt_types.Message {
                    role = .System,
                    content = strings.clone(strings.to_string(bootstrap_buf)),
                    timestamp = time.now(),
                    tool_calls = make([dynamic]agnt_types.Tool_Call),
                })
            }

            // 2. Busca fatos relevantes na memória
            last_msg := a.session.messages[len(a.session.messages)-1]
            if last_msg.role == .User {
                fmt.println("[Debug Agent] Buscando memória RAM...")
                mem_results := memory_recall(a.memory, last_msg.content, 3)
                defer delete(mem_results)

                if a.persistent_memory != nil {
                    fmt.println("[Debug Agent] Buscando memória SQLite...")
                    db_results := memory_db_recall(a.persistent_memory, last_msg.content)
                    defer delete(db_results)

                    fmt.println("[Debug Agent] Buscando relações de grafo...")
                    graph_results := memory_db_trace(a.persistent_memory, last_msg.content)
                    defer delete(graph_results)

                    if len(mem_results) > 0 || len(db_results) > 0 || len(graph_results) > 0 {
                        fmt.println("[Debug Agent] Gerando contexto de memória...")
                        context_msg_buf := strings.builder_make(context.allocator)
                        defer strings.builder_destroy(&context_msg_buf)

                        strings.write_string(&context_msg_buf, "Contexto relevante da memória:\n")
                        for entry in mem_results {
                            fmt.sbprintf(&context_msg_buf, "- [Static] %s: %s\n", entry.key, entry.content)
                        }
                        for entry in db_results {
                            fmt.sbprintf(&context_msg_buf, "- [Learned] %s: %s\n", entry.key, entry.content)
                        }
                        for rel in graph_results {
                            fmt.sbprintf(&context_msg_buf, "- [Relation] %s\n", rel)
                        }

                        append(&extra_system, agnt_types.Message {
                            role = .System,
                            content = strings.clone(strings.to_string(context_msg_buf)),
                            timestamp = time.now(),
                            tool_calls = make([dynamic]agnt_types.Tool_Call),
                        })
                    }
                } else if len(mem_results) > 0 {
                    fmt.println("[Debug Agent] Gerando contexto de memória (RAM only)...")
                    context_msg_buf := strings.builder_make(context.allocator)
                    defer strings.builder_destroy(&context_msg_buf)

                    strings.write_string(&context_msg_buf, "Contexto relevante da memória:\n")
                    for entry in mem_results {
                        fmt.sbprintf(&context_msg_buf, "- [Static] %s: %s\n", entry.key, entry.content)
                    }

                    append(&extra_system, agnt_types.Message {
                        role = .System,
                        content = strings.clone(strings.to_string(context_msg_buf)),
                        timestamp = time.now(),
                        tool_calls = make([dynamic]agnt_types.Tool_Call),
                    })
                }
            }

            // 3. Solicita resposta do LLM
            fmt.println("[Debug Agent] Chamando complete do provider...")
            reply, success := a.provider.complete(a.provider.data, a.session, a.tools[:], extra_system[:])
            fmt.printf("[Debug Agent] Complete retornado. Success: %v\n", success)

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
                                tool_calls = make([dynamic]agnt_types.Tool_Call),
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
                            tool_calls = make([dynamic]agnt_types.Tool_Call),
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
