package agnt_core

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"

import "../agnt_ports"
import "../agnt_types"

// Execução de tool calls de um único turno.
//
// O modelo pode pedir várias tools de uma vez. Elas são independentes na
// maioria dos casos (ler arquivos, buscar na web, chamar APIs), então rodar em
// paralelo corta o tempo do turno. Duas regras:
//
//   * a ordem dos resultados precisa ser a mesma das chamadas — a API exige
//     que cada `tool_call_id` receba seu resultado na mesma sequência;
//   * tools que declaram um `resource` comum (banco, shell, disco) nunca rodam
//     ao mesmo tempo entre si — mas continuam livres para concorrer com tools
//     de outros recursos.
//
// Isso aqui é um pool simples: N threads criadas por turno, cada uma pegando
// o próximo índice livre. Para turnos de 1 a 5 tools, criar threads é barato.

// Quantas tools rodam ao mesmo tempo.
MAX_PARALLEL_TOOLS :: 4

Tool_Outcome :: struct {
    call:    agnt_types.Tool_Call, // referência (vem da sessão)
    result:  agnt_ports.Tool_Result,
    found:   bool,
}

Runner_State :: struct {
    calls:    []agnt_types.Tool_Call,
    tools:    []agnt_ports.Tool,
    outcomes: []Tool_Outcome,
    next:     int, // próximo índice a pegar
    lock:     sync.Mutex,

    // Um mutex por recurso exclusivo. Recursos são poucos e conhecidos em
    // tempo de execução, então um array pequeno basta (sem alocar mapa).
    resource_names: [8]string,
    resource_count: int,
    resource_locks: [8]sync.Mutex,
    resource_lock:  sync.Mutex, // protege o cadastro acima
}

// Índice (estável) do recurso, cadastrando-o na primeira vez.
resource_slot :: proc(state: ^Runner_State, resource: string) -> int {
    if len(resource) == 0 do return -1

    sync.mutex_lock(&state.resource_lock)
    defer sync.mutex_unlock(&state.resource_lock)

    for i in 0..<state.resource_count {
        if state.resource_names[i] == resource do return i
    }
    if state.resource_count >= len(state.resource_names) do return -1
    slot := state.resource_count
    state.resource_names[slot] = resource
    state.resource_count += 1
    return slot
}

// Pega o próximo índice disponível (-1 quando acabou).
take_index :: proc(state: ^Runner_State) -> int {
    sync.mutex_lock(&state.lock)
    defer sync.mutex_unlock(&state.lock)
    if state.next >= len(state.calls) do return -1
    idx := state.next
    state.next += 1
    return idx
}

find_tool :: proc(tools: []agnt_ports.Tool, name: string) -> (agnt_ports.Tool, bool) {
    for t in tools {
        if t.name == name do return t, true
    }
    return {}, false
}

run_one :: proc(state: ^Runner_State, idx: int) {
    call := state.calls[idx]
    tool, found := find_tool(state.tools, call.function.name)
    if !found {
        state.outcomes[idx] = Tool_Outcome{call = call, found = false}
        return
    }

    slot := resource_slot(state, tool.resource)
    if slot >= 0 do sync.mutex_lock(&state.resource_locks[slot])
    defer if slot >= 0 do sync.mutex_unlock(&state.resource_locks[slot])

    result := tool.execute(tool.data, call.function.arguments)
    state.outcomes[idx] = Tool_Outcome{call = call, result = result, found = true}
}

worker :: proc(t: ^thread.Thread) {
    state := cast(^Runner_State)t.data
    for {
        idx := take_index(state)
        if idx < 0 do return
        run_one(state, idx)
    }
}

// Executa as chamadas e devolve os resultados na ordem original.
// Strings dentro de `outcomes` pertencem ao chamador.
run_tool_calls :: proc(calls: []agnt_types.Tool_Call, tools: []agnt_ports.Tool) -> []Tool_Outcome {
    outcomes := make([]Tool_Outcome, len(calls))
    if len(calls) == 0 do return outcomes

    state := Runner_State {
        calls    = calls,
        tools    = tools,
        outcomes = outcomes,
    }

    // Uma chamada só (ou nenhuma) não ganha nada com thread.
    if len(calls) == 1 {
        for i in 0..<len(calls) do run_one(&state, i)
        return outcomes
    }

    workers := min(MAX_PARALLEL_TOOLS, len(calls))
    threads := make([]^thread.Thread, workers)
    for i in 0..<workers {
        threads[i] = thread.create(worker)
        threads[i].data = &state
        thread.start(threads[i])
    }
    for i in 0..<workers {
        thread.join(threads[i])
        thread.destroy(threads[i])
    }
    delete(threads)

    return outcomes
}
