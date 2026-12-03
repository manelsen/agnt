package tools

import "../../agnt_ports"
import "../../agnt_types"
import "../../agnt_util"
import "../providers"
import "core:strings"
import "core:time"

// --- One-Shot Channel (Para Sub-Agentes) ---
OneShot_Channel :: struct {
    task: string,
    delivered: bool,
    response: string,
}

oneshot_send :: proc(self: rawptr, msg: agnt_types.Message) -> bool {
    s := cast(^OneShot_Channel)self
    if msg.role == .Assistant {
        s.response = strings.clone(msg.content)
    }
    return true
}

oneshot_poll :: proc(self: rawptr) -> (agnt_types.Message, bool) {
    s := cast(^OneShot_Channel)self
    if !s.delivered {
        s.delivered = true
        return agnt_types.Message{
            role = .User,
            content = strings.clone(s.task),
            timestamp = time.now(),
            tool_calls = make([dynamic]agnt_types.Tool_Call),
        }, true
    }
    // Retorna falso após a primeira entrega para que o loop saiba que acabou
    // No agent_loop atual, poll falhando causa um sleep(500ms). Precisamos de uma forma
    // de encerrar o loop ou modificar o agent_loop para respeitar um sinal de saída.
    // Como workaround, podemos retornar a resposta diretamente e abortar.
    return {}, false 
}

// --- Delegation Tool ---
Delegation_Tool_Data :: struct {
    api_base: string,
    api_key:  string,
    model:    string,
    workspace: string,
    // Repassado ao sandbox do shell do sub-agente: o sub-agente não pode
    // escapar do isolamento que o agente principal tem.
    state_root: string,
}

delegate_task_exec :: proc(self: rawptr, args_json: string) -> agnt_ports.Tool_Result {
    data := cast(^Delegation_Tool_Data)self
    
    args := agnt_util.args_parse(args_json)
    defer agnt_util.args_destroy(&args)
    if !args.ok {
        return {false, "", strings.clone("Argumentos inválidos. Esperado: {\"identity\": \"...\", \"task\": \"...\"}")}
    }
    identity := agnt_util.args_string(&args, "identity")
    task := agnt_util.args_string(&args, "task")

    // Cria a sessão isolada
    session := new(agnt_types.Session)
    session.id = "sub-agent-session"
    session.messages = make([dynamic]agnt_types.Message)
    defer {
        for &m in session.messages do agnt_types.message_destroy(&m)
        delete(session.messages)
        free(session)
    }

    // Configura o Provider para o sub-agente
    provider := providers.make_compatible_provider(data.api_base, data.api_key, data.model)
    defer providers.destroy_compatible_provider(&provider)

    // Configura ferramentas base (Sem recursão de delegação para evitar loops infinitos)
    workspace_tools := make_workspace_tools(data.workspace)
    defer destroy_workspace_tools(&workspace_tools)
    web_tools := make_web_tools(data.workspace)
    defer destroy_web_tools(&web_tools)
    exec_tools := make_execution_tools(data.workspace, data.state_root)
    defer destroy_execution_tools(&exec_tools)

    sub_tools := make([dynamic]agnt_ports.Tool)
    defer delete(sub_tools)
    for t in workspace_tools do append(&sub_tools, t)
    for t in web_tools       do append(&sub_tools, t)
    for t in exec_tools      do append(&sub_tools, t)

    // Injeta a identidade como System prompt
    append(&session.messages, agnt_types.Message{
        role = .System,
        content = strings.clone(identity),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    })

    // Adiciona a tarefa como User prompt
    append(&session.messages, agnt_types.Message{
        role = .User,
        content = strings.clone(task),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    })

    // Executa a inferência proceduralmente (sem usar o agent_loop infinito)
    // Nós emulamos o ciclo do agent_loop para ferramentas
    extra_system := make([]agnt_types.Message, 0)
    
    for _ in 0..<10 { // Máximo de 10 passos para evitar loops infinitos
        reply, success := provider.complete(provider.data, session, sub_tools[:], extra_system)
        if !success {
            return {false, "", strings.clone("Falha na inferência do sub-agente.")}
        }

        if len(reply.tool_calls) > 0 {
            append(&session.messages, reply)
            for tc in reply.tool_calls {
                tool_found := false
                for t in sub_tools {
                    if t.name == tc.function.name {
                        result := t.execute(t.data, tc.function.arguments)
                        tool_msg := agnt_types.Message {
                            role = .Tool,
                            content = strings.clone(result.success ? result.output : result.error),
                            // `tc.id` pertence à reply, que entra na sessão e é
                            // liberada no defer: o tool message precisa da cópia.
                            tool_call_id = strings.clone(tc.id),
                            timestamp = time.now(),
                            tool_calls = make([dynamic]agnt_types.Tool_Call),
                        }
                        // Contrato de `Tool_Result`: o chamador libera as strings
                        // depois de copiar o texto escolhido.
                        agnt_ports.tool_result_destroy(&result)
                        append(&session.messages, tool_msg)
                        tool_found = true
                        break
                    }
                }
                if !tool_found {
                    append(&session.messages, agnt_types.Message {
                        role = .Tool,
                        content = strings.clone("Erro: Ferramenta não encontrada."),
                        tool_call_id = strings.clone(tc.id),
                        timestamp = time.now(),
                        tool_calls = make([dynamic]agnt_types.Tool_Call),
                    })
                }
            }
            continue // Próximo ciclo para enviar resultados
        }

        // Se não houver tool calls, é a resposta final. O conteúdo é
        // transferido para o resultado; o resto da `reply` é liberado aqui.
        content := reply.content
        reply.content = ""
        agnt_types.message_destroy(&reply)
        return {true, content, ""}
    }

    return {false, "", strings.clone("Sub-agente excedeu o limite máximo de turnos (10).")}
}

make_delegation_tools :: proc(api_base: string, api_key: string, model: string, workspace: string, state_root := "") -> [dynamic]agnt_ports.Tool {
    tools := make([dynamic]agnt_ports.Tool)
    
    data := new(Delegation_Tool_Data)
    data.api_base = strings.clone(api_base)
    data.api_key = strings.clone(api_key)
    data.model = strings.clone(model)
    data.workspace = strings.clone(workspace)
    data.state_root = strings.clone(state_root)

    append(&tools, agnt_ports.Tool{
        data = data,
        name = "delegate_task",
                resource = "delegate",
        description = "Delega uma sub-tarefa para um novo Agente autônomo. Você define a identidade/especialidade dele e a tarefa. Ele tem acesso ao workspace, shell e web. Use para paralelizar pensamentos ou isolar código complexo.",
        parameters_json = `{"type": "object", "properties": {"identity": {"type": "string", "description": "System prompt definindo quem o sub-agente é (ex: 'Você é um engenheiro de dados Python expert')."}, "task": {"type": "string", "description": "A tarefa específica que ele deve realizar e reportar de volta."}}, "required": ["identity", "task"]}`,
        execute = delegate_task_exec,
    })

    return tools
}

// O construtor clona todos os campos; o destrutor é dono do `data` e do array.
// O chamador registra UM defer, na ordem inversa da criação.
destroy_delegation_tools :: proc(tools: ^[dynamic]agnt_ports.Tool) {
    if tools == nil do return
    if len(tools^) > 0 {
        if data := cast(^Delegation_Tool_Data)tools[0].data; data != nil {
            if len(data.api_base) > 0 do delete(data.api_base)
            if len(data.api_key) > 0 do delete(data.api_key)
            if len(data.model) > 0 do delete(data.model)
            if len(data.workspace) > 0 do delete(data.workspace)
            if len(data.state_root) > 0 do delete(data.state_root)
            free(data)
        }
    }
    delete(tools^)
    tools^ = nil
}
