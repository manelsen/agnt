package agnt_core

import "core:fmt"
import "core:mem"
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

// Teto de saída de tool que entra no histórico. Uma tool que devolve um arquivo
// enorme (ou um servidor MCP malicioso) não pode inflar o contexto: o texto é
// cortado e o modelo recebe um marcador dizendo que faltou conteúdo.
MAX_TOOL_OUTPUT :: 32 * 1024

// Teto de saída de um TURNO inteiro. Um turno pode ter até
// MAX_TOOL_ITERATIONS rounds de MAX_PARALLEL_TOOLS tools cada; sem teto
// agregado, o histórico chegaria a MAX_TOOL_ITERATIONS * 4 * 32 KiB (30
// rounds: ~3,6 MiB) ANTES de qualquer poda — `trim_history` só roda uma vez
// por mensagem do usuário, não durante o turno. O orçamento abaixo é o que
// impede esse crescimento; o teto de 30 rounds não é um teto de memória.
//
// 256 KiB = 8 * MAX_TOOL_OUTPUT: uma tool sozinha continua com seus 32 KiB
// inteiros; o orçamento só aperta quando o turno acumula.
MAX_TURN_OUTPUT :: 8 * MAX_TOOL_OUTPUT

// Marcador quando o corte foi por orçamento do turno, e não por tamanho da
// própria saída. Distinto de propósito: o modelo precisa saber que a chamada
// não foi a culpada e que pedir de novo não vai trazer o resto.
TURN_BUDGET_MARKER :: "\n\n[orçamento de saída do turno esgotado: %d bytes restantes de %d]"

// Corta `text` em `limit` bytes, sem partir um code point UTF-8, e acrescenta um
// marcador. Devolve uma alocação nova (quem chama libera) e se truncou.
truncate_tool_output :: proc(
    text: string,
    limit := MAX_TOOL_OUTPUT,
    marker_format := "\n\n[saída truncada: %d bytes no total, exibidos os primeiros %d]",
) -> (out: string, truncated: bool) {
    if len(text) <= limit do return strings.clone(text), false

    cut := limit
    // Volta até o começo de um code point: bytes de continuação são 10xxxxxx.
    for cut > 0 && (text[cut] & 0xC0) == 0x80 {
        cut -= 1
    }

    marker := fmt.aprintf(marker_format, len(text), cut)
    defer delete(marker)

    head := strings.concatenate({text[:cut], marker})
    return head, true
}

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

    // Orçamento de contexto do turno: bytes que ainda podem entrar no
    // histórico. Cada resultado consome o que usa; quando acaba, o resto é
    // cortado. Protegido por `budget_lock` — tools de recursos diferentes
    // rodam em paralelo e todas debitam da mesma conta.
    budget_left:  int,
    budget_lock:  sync.Mutex,

    // Alocador do fio que chamou `run_tool_calls`. As threads de trabalho NÃO
    // herdam o contexto do pai: sem repassar isto, a saída de uma tool era
    // alocada no heap do fio e liberada pelo alocador do pai (com o tracking
    // allocator dos testes isso aparece como `bad free`; em produção é o mesmo
    // heap e o erro fica silencioso, que é pior).
    allocator: mem.Allocator,
}

// Quanto do orçamento `text` pode ocupar. Chamado com `budget_lock` preso.
// Devolve o limite efetivo para esta saída: o menor entre o teto por tool e o
// que resta do turno. Nunca devolve 0: uma tool sem nenhum byte de saída deixa
// o modelo sem saber o que aconteceu, e o mínimo `MIN_TOOL_OUTPUT` mantém algo
// legível com o marcador.
MIN_TOOL_OUTPUT :: 512

budget_claim :: proc(state: ^Runner_State, size: int) -> (limit: int, from_turn: bool) {
    // Primeiro o teto da própria saída. Uma tool que devolve 1 MiB é grande por
    // conta própria: o aviso tem que ser "saída truncada", não "orçamento do
    // turno", senão o modelo culpa o turno e tenta de novo à toa.
    per_tool := min(size, MAX_TOOL_OUTPUT)
    if per_tool <= state.budget_left {
        state.budget_left -= per_tool
        return per_tool, false
    }

    // Só aqui o turno é o gargalo.
    limit = state.budget_left
    if limit < MIN_TOOL_OUTPUT do limit = MIN_TOOL_OUTPUT
    state.budget_left -= min(per_tool, limit)
    if state.budget_left < 0 do state.budget_left = 0
    return limit, true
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

    // Política de contexto: vale para toda tool, inclusive MCP de terceiro.
    // Truncar não é falhar — o modelo recebe o começo e sabe que foi cortado.
    //
    // Duas barreiras, nesta ordem: o teto da própria saída (32 KiB) e o
    // orçamento do turno (256 KiB no total). O débito acontece aqui, com o
    // lock, porque tools de recursos diferentes rodam ao mesmo tempo.
    field := &result.output if result.success else &result.error
    if len(field^) > 0 {
        sync.mutex_lock(&state.budget_lock)
        limit, from_turn := budget_claim(state, len(field^))
        sync.mutex_unlock(&state.budget_lock)

        if len(field^) > limit {
            format := TURN_BUDGET_MARKER if from_turn else "\n\n[saída truncada: %d bytes no total, exibidos os primeiros %d]"
            truncated, _ := truncate_tool_output(field^, limit, format)
            delete(field^)
            field^ = truncated
        }
    }

    state.outcomes[idx] = Tool_Outcome{call = call, result = result, found = true}
}

worker :: proc(t: ^thread.Thread) {
    state := cast(^Runner_State)t.data
    context.allocator = state.allocator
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
        calls       = calls,
        tools       = tools,
        outcomes    = outcomes,
        budget_left = MAX_TURN_OUTPUT,
        allocator   = context.allocator,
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
        // `free`, não `destroy`: em alguns builds do core (`thread.destroy`)
        // some sob `-vet`/"unused" e a thread fica alocada. `free` com o
        // alocador de criação é o par explícito de `create`.
        free(threads[i])
    }
    delete(threads)

    return outcomes
}
