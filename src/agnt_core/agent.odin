package agnt_core

import "../agnt_types"
import "../agnt_ports"
import "core:fmt"
import "core:time"
import "core:strings"
import "core:os"

// Imprime mensagens de diagnóstico interno apenas quando AGNT_DEBUG estiver definido.
dbg :: proc(msg: string) {
    if v, ok := os.lookup_env("AGNT_DEBUG", context.temp_allocator); ok && len(v) > 0 && v != "0" {
        fmt.println(msg)
    }
}

Agent :: struct {
    session:           ^agnt_types.Session,
    provider:          agnt_ports.Provider,
    channel:           agnt_ports.Channel,
    memory:            ^Memory,
    persistent_memory: ^Memory_DB, // SQLite
    tools:             [dynamic]agnt_ports.Tool,
    is_first_run:      bool,
    // Prazo de um turno inteiro. 0 = sem limite (AGNT_TURN_DEADLINE=0).
    turn_deadline:     time.Duration,
    // Onde `session.json` mora. Vazio = não persistir (usado nos testes).
    state_root:        string,
}

// Grava a sessão ao fim do turno.
//
// Guardo o histórico enquanto houver `assistant(tool_calls)` sem os `tool`
// correspondentes? Não: o ponto de gravação é depois do laço interno, quando
// todo tool_call já tem resultado (RFC 005 §2.2).
persist_session :: proc(a: ^Agent) {
    if len(a.state_root) == 0 do return
    if len(a.session.messages) == 0 do return
    if !session_save(a.session, a.state_root) {
        fmt.println("[Sessão] falha ao gravar; o turno segue.")
    }
}

// Quantas mensagens (fora do system) seguem no histórico enviado ao LLM.
MAX_HISTORY_MESSAGES :: 40

// Diretriz reinjetada a cada turno. Constante de propósito: evita uma
// alocação por ciclo em `agent_loop`.
MEMORY_DIRECTIVE: string : "DIRETRIZ DE MEMÓRIA: Seja proativo. Sempre que aprender um fato novo, use 'remember'. Sempre que identificar uma relação entre entidades (pessoas, lugares, conceitos), use 'connect' para mapear seu mapa mental. Não peça permissão."

// Quantos ciclos de tool call um único turno pode dar. Sem teto, um modelo que
// insiste em chamar ferramenta nunca devolve resposta final e o turno gira para
// sempre — o usuário fica sem retorno e o processo queima CPU e tokens.
MAX_TOOL_ITERATIONS :: 12

// Descarta as mensagens mais antigas quando o histórico cresce demais,
// evitando estourar a janela de contexto do modelo em sessões longas.
// Libera as strings de uma mensagem que saiu do histórico. O array
// `tool_calls` também é liberado; as strings dentro de cada `Tool_Call` foram
// clonadas na leitura da resposta e não têm outro dono.
free_message_strings :: proc(msg: ^agnt_types.Message) {
    if len(msg.content) > 0 do delete(msg.content)
    if len(msg.tool_call_id) > 0 do delete(msg.tool_call_id)
    for tc in msg.tool_calls {
        if len(tc.id) > 0 do delete(tc.id)
        if len(tc.type) > 0 do delete(tc.type)
        if len(tc.function.name) > 0 do delete(tc.function.name)
        if len(tc.function.arguments) > 0 do delete(tc.function.arguments)
    }
    delete(msg.tool_calls)
    msg^ = {}
}

// Poda o histórico para caber no orçamento de contexto.
//
// Antes isto era um laço local que andava o corte enquanto a mensagem fosse
// `.Tool` ou tivesse `tool_calls`. Duas regras de "fronteira de turno" moraram em
// arquivos diferentes (`trim_history` aqui, `session_valid_prefix` na carga),
// com implementações distintas da mesma ideia — e é exatamente essa fronteira
// que, quando erra, produz histórico recusado pela API (400) ou, pior, um
// `tool` sem o `assistant` que o declarou.
//
// Agora a fronteira é uma só, `session_cut_frontier`, usada pelos dois.
trim_history :: proc(a: ^Agent) {
    msgs := a.session.messages
    if len(msgs) <= MAX_HISTORY_MESSAGES do return

    cut := session_cut_frontier(msgs[:], len(msgs) - MAX_HISTORY_MESSAGES)
    if cut >= len(msgs) do return

    for i in 0 ..< cut {
        // Todo content guardado na sessão é alocado no heap (ver comentário em
        // `agent_loop` sobre nunca guardar literais), então é seguro liberar.
        free_message_strings(&msgs[i])
    }
    remaining := len(msgs) - cut
    copy(msgs[:remaining], msgs[cut:])
    resize(&a.session.messages, remaining)
}

// `defer` dentro de um `for` só executa no retorno da função: para limpar a
// cada iteração é preciso uma chamada explícita.
free_extra_system :: proc(extra_system: ^[dynamic]agnt_types.Message) {
    for m in extra_system {
        // `MEMORY_DIRECTIVE` é literal estático: liberar seria memória inválida.
        if len(m.content) > 0 && raw_data(m.content) != raw_data(MEMORY_DIRECTIVE) {
            delete(m.content)
        }
        delete(m.tool_calls)
    }
    delete(extra_system^)
}


// Monta o bloco de "contexto relevante" da memória em uma string alocada.
build_memory_context :: proc(mem: []Memory_Entry, db: []Memory_Entry, graph: []string) -> string {
    sb := strings.builder_make(context.allocator)
    strings.write_string(&sb, "Contexto relevante da memória:\n")
    for entry in mem {
        fmt.sbprintf(&sb, "- [Static] %s: %s\n", entry.key, entry.content)
    }
    for entry in db {
        fmt.sbprintf(&sb, "- [Learned] %s: %s\n", entry.key, entry.content)
    }
    for rel in graph {
        fmt.sbprintf(&sb, "- [Relation] %s\n", rel)
    }
    content := strings.clone(strings.to_string(sb))
    strings.builder_destroy(&sb)
    return content
}

agent_loop :: proc(a: ^Agent) {
    if a.is_first_run {
        fmt.println("[Core] Modo Bootstrap Ativado! (Arquivo BOOTSTRAP.md detectado)")
    }

    for {
        // Parada pedida enquanto esperávamos mensagem: saída limpa, sem turno
        // em andamento para terminar.
        if stop_requested() {
            fmt.println("[Core] Sinal de parada recebido. Encerrando.")
            return
        }

        msg, ok := a.channel.poll(a.channel.data)
        if !ok {
            if stop_requested() {
                fmt.println("[Core] Sinal de parada recebido. Encerrando.")
                return
            }
            if a.channel.is_closed != nil && a.channel.is_closed(a.channel.data) {
                fmt.println("[Core] Canal encerrado. Até logo!")
                return
            }
            time.sleep(500 * time.Millisecond)
            continue
        }

        fmt.printf("[Core] Nova msg: %s\n", msg.content)

        // Comandos especiais do canal CLI
        trimmed := strings.trim_space(msg.content)
        if trimmed == "/exit" || trimmed == "/quit" {
            a.channel.send(a.channel.data, agnt_types.Message{
                role = .Assistant,
                content = "Até logo!",
                timestamp = time.now(),
                tool_calls = make([dynamic]agnt_types.Tool_Call),
            })
            return
        }
        if trimmed == "/help" {
            a.channel.send(a.channel.data, agnt_types.Message{
                role = .Assistant,
                content = "Comandos disponíveis:\n" +
                          "  /help      - mostra esta ajuda\n" +
                          "  /bootstrap - reativa o modo de configuração de identidade\n" +
                          "  /memory    - lista o que está na memória SQLite\n" +
                          "  /exit      - encerra o agente\n" +
                          "Qualquer outra coisa é enviada ao modelo.",
                timestamp = time.now(),
                tool_calls = make([dynamic]agnt_types.Tool_Call),
            })
            continue
        }
        if trimmed == "/memory" {
            a.channel.send(a.channel.data, agnt_types.Message{
                role = .Assistant,
                content = memory_db_dump(a.persistent_memory),
                timestamp = time.now(),
                tool_calls = make([dynamic]agnt_types.Tool_Call),
            })
            continue
        }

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
        dbg("[Debug Agent] Adicionando msg à sessão...")
        append(&a.session.messages, msg)
        when #config(DEBUG_MEM, false) {
            fmt.printf("[DBG mem] antes do trim: %d msgs, RSS? (build debug)\n", len(a.session.messages))
        }
        trim_history(a)
        when #config(DEBUG_MEM, false) {
            fmt.printf("[DBG mem] depois do trim: %d msgs\n", len(a.session.messages))
        }

        // Loop de processamento (incluindo possíveis chamadas de ferramentas)
        tool_rounds := 0
        clock := turn_clock_begin(a.turn_deadline)
        for {
            // 1. Prepara mensagens de sistema temporárias
            dbg("[Debug Agent] Criando extra_system dynamic array...")
            extra_system := make([dynamic]agnt_types.Message, context.allocator)

            // 0. Meta-Instrução de Memória
            //
            // Texto constante: clonar por turno era alocação pura num laço que
            // roda uma vez por ciclo de tool. A mensagem é liberada em
            // `free_extra_system`, que ignora conteúdo marcado como estático.
            dbg("[Debug Agent] Adicionando memory_meta...")
            append(&extra_system, agnt_types.Message {
                role = .System,
                content = MEMORY_DIRECTIVE, // estático: não liberar
                timestamp = time.now(),
                tool_calls = make([dynamic]agnt_types.Tool_Call),
            })


            // 1. Injeção de Instruções de Bootstrap
            if a.is_first_run {
                dbg("[Debug Agent] Gerando bootstrap context...")
                bootstrap_buf := strings.builder_make(context.allocator)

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
                strings.builder_destroy(&bootstrap_buf)
            }

            // 2. Busca fatos relevantes na memória
            last_msg := a.session.messages[len(a.session.messages)-1]
            if last_msg.role == .User {
                dbg("[Debug Agent] Buscando memória RAM...")
                mem_results := memory_recall(a.memory, last_msg.content, 3)

                db_results: [dynamic]Memory_Entry
                graph_results: [dynamic]string
                if a.persistent_memory != nil {
                    dbg("[Debug Agent] Buscando memória SQLite...")
                    db_results = memory_db_recall(a.persistent_memory, last_msg.content)

                    dbg("[Debug Agent] Buscando relações de grafo...")
                    graph_results = memory_db_trace(a.persistent_memory, last_msg.content)
                }

                if len(mem_results) > 0 || len(db_results) > 0 || len(graph_results) > 0 {
                    dbg("[Debug Agent] Gerando contexto de memória...")
                    append(&extra_system, agnt_types.Message {
                        role = .System,
                        content = build_memory_context(mem_results[:], db_results[:], graph_results[:]),
                        timestamp = time.now(),
                        tool_calls = make([dynamic]agnt_types.Tool_Call),
                    })
                }

                // Liberação explícita: `defer` dentro de `if` só roda no retorno
                // da função, o que acumularia memória a cada turno de tool.
                delete(mem_results)
                delete(db_results)
                delete(graph_results)
            }

            // 3.0 Fronteira: prazo do turno.
            //
            // Checado aqui, e não no meio da requisição: cancelar um POST
            // aberto deixaria o histórico com um `tool_call` sem resultado, que
            // a API recusa no envio seguinte (RFC 002 §2.1).
            if expired, elapsed := turn_clock_expired(&clock); expired {
                fmt.printf("[Core] Turno excedeu %v (decorrido: %v); encerrando.\n",
                    clock.deadline, elapsed)
                a.channel.send(a.channel.data, agnt_types.Message{
                    role = .Assistant,
                    content = strings.clone(fmt.tprintf(
                        "Parei: este turno passou do prazo de %v (decorrido: %v) depois de %d ciclo(s) de ferramentas. " +
                        "O histórico foi mantido; peça a continuação ou reformule o pedido em partes menores.",
                        clock.deadline, elapsed, tool_rounds)),
                    timestamp = time.now(),
                    tool_calls = make([dynamic]agnt_types.Tool_Call),
                })
                break
            }

            // 3. Solicita resposta do LLM
            dbg("[Debug Agent] Chamando complete do provider...")
            if a.provider.status_hint != nil do a.provider.status_hint(a.provider.data)
            reply, success := a.provider.complete(a.provider.data, a.session, a.tools[:], extra_system[:])
            dbg(fmt.tprintf("[Debug Agent] Complete retornado. Success: %v", success))
            free_extra_system(&extra_system)

            if !success {
                reason := ""
                if a.provider.last_error != nil do reason = a.provider.last_error(a.provider.data)
                if len(reason) > 0 {
                    fmt.printf("[Core Error] Falha na resposta do LLM: %s\n", reason)
                    a.channel.send(a.channel.data, agnt_types.Message{
                        role = .Assistant,
                        content = strings.clone(fmt.tprintf("Não consegui falar com o provedor.\n%s", reason)),
                        timestamp = time.now(),
                        tool_calls = make([dynamic]agnt_types.Tool_Call),
                    })
                } else {
                    fmt.println("[Core Error] Falha na resposta do LLM.")
                }
                break
            }

            // 5. Verifica se há Tool Calls
            if len(reply.tool_calls) > 0 {
                tool_rounds += 1
                if tool_rounds > MAX_TOOL_ITERATIONS {
                    fmt.printf("[Core] Limite de %d ciclos de tools atingido; encerrando o turno.\n", MAX_TOOL_ITERATIONS)
                    a.channel.send(a.channel.data, agnt_types.Message{
                        role = .Assistant,
                        content = strings.clone(fmt.tprintf(
                            "Parei após %d ciclos de ferramentas sem chegar a uma resposta final. " +
                            "O histórico foi mantido: peça a continuação ou reformule o pedido.",
                            MAX_TOOL_ITERATIONS)),
                        timestamp = time.now(),
                        tool_calls = make([dynamic]agnt_types.Tool_Call),
                    })
                    break
                }

                fmt.printf("[Core] IA solicitou %d tool calls.\n", len(reply.tool_calls))
                append(&a.session.messages, reply)

                // Tools independentes do mesmo turno rodam em paralelo; a
                // ordem dos resultados é preservada (a API exige).
                for tc in reply.tool_calls {
                    fmt.printf("[Core] Executando tool: %s(%s)\n", tc.function.name, tc.function.arguments)
                }

                // Sinal no meio do turno: não começa um round novo de tools.
                // O turno termina com o que já foi executado, para o histórico
                // ficar consistente (todo tool_call com resultado).
                if stop_requested() {
                    fmt.println("[Core] Sinal de parada: encerrando o turno antes do próximo round.")
                    break
                }

                outcomes := run_tool_calls(reply.tool_calls[:], a.tools[:])
                for i in 0..<len(outcomes) {
                    outcome := &outcomes[i]

                    if !outcome.found {
                        append(&a.session.messages, agnt_types.Message {
                            role = .Tool,
                            content = strings.clone("Erro: Ferramenta não encontrada."),
                            tool_call_id = strings.clone(outcome.call.id),
                            timestamp = time.now(),
                            tool_calls = make([dynamic]agnt_types.Tool_Call),
                        })
                        continue
                    }

                    result := outcome.result
                    // Copia para o heap antes de qualquer outra alocação: um
                    // `result.output` grande fica num bloco separado e não pode
                    // ser realocado depois de guardado na sessão.
                    content := strings.clone(result.success ? result.output : result.error)
                    if len(result.output) > 0 do delete(result.output)
                    if len(result.error) > 0 do delete(result.error)

                    append(&a.session.messages, agnt_types.Message {
                        role = .Tool,
                        content = content,
                        tool_call_id = strings.clone(outcome.call.id),
                        timestamp = time.now(),
                        tool_calls = make([dynamic]agnt_types.Tool_Call),
                    })
                }
                delete(outcomes)

                // Continua no loop para enviar os resultados de volta ao LLM
                continue
            }

            // 6. Resposta final sem ferramentas
            fmt.printf("[Core] Resposta gerada: %s\n", reply.content)
            append(&a.session.messages, reply)
            a.channel.send(a.channel.data, reply)
            break
        }

        // Fim do turno, qualquer que tenha sido o caminho de saída (resposta
        // final, prazo estourado, erro do provedor, sinal de parada). Um único
        // ponto de gravação evita o histórico meio-escrito.
        persist_session(a)
    }
}
