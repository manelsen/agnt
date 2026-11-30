package tools

import "../../agnt_ports"
import "../../agnt_types"
import "../providers"
import "core:strings"
import "core:time"
import "core:encoding/json"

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
    
    Args :: struct { identity: string, task: string }
    args: Args
    if json.unmarshal(transmute([]byte)args_json, &args) != nil {
        return {false, "", "Argumentos inválidos. Esperado: {\"identity\": \"...\", \"task\": \"...\"}"}
    }

    // Cria a sessão isolada
    session := new(agnt_types.Session)
    session.id = "sub-agent-session"
    session.messages = make([dynamic]agnt_types.Message)
    defer {
        for m in session.messages {
            delete(m.content)
            delete(m.tool_calls)
        }
        delete(session.messages)
        free(session)
    }

    // Configura o Provider para o sub-agente
    provider := providers.make_compatible_provider(data.api_base, data.api_key, data.model)

    // Configura ferramentas base (Sem recursão de delegação para evitar loops infinitos)
    workspace_tools := make_workspace_tools(data.workspace)
    defer delete(workspace_tools)
    web_tools := make_web_tools(data.workspace)
    defer delete(web_tools)
    exec_tools := make_execution_tools(data.workspace, data.state_root)
    defer destroy_execution_tools(exec_tools)
    defer delete(exec_tools)

    sub_tools := make([dynamic]agnt_ports.Tool)
    defer delete(sub_tools)
    for t in workspace_tools do append(&sub_tools, t)
    for t in web_tools       do append(&sub_tools, t)
    for t in exec_tools      do append(&sub_tools, t)

    // Injeta a identidade como System prompt
    append(&session.messages, agnt_types.Message{
        role = .System,
        content = strings.clone(args.identity),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    })

    // Adiciona a tarefa como User prompt
    append(&session.messages, agnt_types.Message{
        role = .User,
        content = strings.clone(args.task),
        timestamp = time.now(),
        tool_calls = make([dynamic]agnt_types.Tool_Call),
    })

    // Executa a inferência proceduralmente (sem usar o agent_loop infinito)
    // Nós emulamos o ciclo do agent_loop para ferramentas
    extra_system := make([]agnt_types.Message, 0)
    
    for _ in 0..<10 { // Máximo de 10 passos para evitar loops infinitos
        reply, success := provider.complete(provider.data, session, sub_tools[:], extra_system)
        if !success {
            return {false, "", "Falha na inferência do sub-agente."}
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
                            tool_call_id = tc.id,
                            timestamp = time.now(),
                            tool_calls = make([dynamic]agnt_types.Tool_Call),
                        }
                        append(&session.messages, tool_msg)
                        tool_found = true
                        break
                    }
                }
                if !tool_found {
                    append(&session.messages, agnt_types.Message {
                        role = .Tool,
                        content = strings.clone("Erro: Ferramenta não encontrada."),
                        tool_call_id = tc.id,
                        timestamp = time.now(),
                        tool_calls = make([dynamic]agnt_types.Tool_Call),
                    })
                }
            }
            continue // Próximo ciclo para enviar resultados
        }

        // Se não houver tool calls, é a resposta final
        return {true, reply.content, ""}
    }

    return {false, "", "Sub-agente excedeu o limite máximo de turnos (10)."}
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
