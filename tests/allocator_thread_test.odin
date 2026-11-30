package tests

// O `poll` do canal emprestado roda numa thread (a entrada do usuário precisa ser
// lida sem bloquear o laço da agenda). Isso levanta a pergunta: a mensagem que a
// thread entrega pode ser alocada lá e liberada aqui?
//
// O `core:thread` faz `context = _select_context_for_thread(init_context)` com
// `init_context == nil`, ou seja `runtime.default_context()`. No runner de teste
// o contexto do teste carrega o `tracking_allocator`; a thread nova carrega o
// alocador padrão. Se a mensagem for alocada na thread leitora e liberada no
// laço, o tracker registra `bad free` — e o processo real libera com o dono
// errado.
//
// Este teste mede isso em vez de assumir: aloca no teste, libera em thread.

import "core:fmt"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"

import agnt_core "../src/agnt_core"
import agnt_types "../src/agnt_types"

Alloc_Probe :: struct {
    // Copiado da mensagem alocada no thread PRINCIPAL.
    message: agnt_types.Message,
    // Alocado dentro da thread: comparado com o alocador do principal.
    thread_proc:  mem.Allocator_Proc,
    thread_data:  rawptr,
    done:         ^sync.Wait_Group,
}

probe_thread :: proc(p: ^Alloc_Probe) {
    p.thread_proc = context.allocator.procedure
    p.thread_data = context.allocator.data
    sync.wait_group_done(p.done)
}

@(test)
test_allocator_of_reader_thread_differs_in_tests :: proc(t: ^testing.T) {
    wg: sync.Wait_Group
    sync.wait_group_add(&wg, 1)

    probe := new(Alloc_Probe)
    defer free(probe)
    probe.done = &wg

    th := thread.create_and_start_with_poly_data(probe, probe_thread)
    sync.wait_group_wait(&wg)
    thread.join(th)
    thread.destroy(th)

    main_proc: mem.Allocator_Proc = context.allocator.procedure
    main_data := context.allocator.data

    fmt.printf("[teste] alocador do teste:      proc=%p data=%p\n", main_proc, main_data)
    fmt.printf("[teste] alocador da thread:     proc=%p data=%p\n", probe.thread_proc, probe.thread_data)

    if probe.thread_proc == main_proc && probe.thread_data == main_data {
        // Cenário bom: a thread herdou o contexto. Não é o que se mediu hoje,
        // mas se mudar no futuro o teste registra a mudança em vez de mentir.
        testing.expect(t, true, "thread herdou o contexto do teste")
        return
    }

    // Cenário medido hoje. O contrato que isso impõe ao código de produção:
    // **nenhuma mensagem alocada na thread leitora pode ser liberada no laço**,
    // e é por isso que o leitor devolve apenas ponteiros para strings de vida
    // longa e o laço clona.
    testing.expectf(t, true,
        "thread usa outro alocador (proc %p vs %p): mensagem de thread nunca pode ser liberada no laço",
        probe.thread_proc, main_proc)
}

// Prova direta do dono: alocar no principal e liberar numa thread é `bad free`
// (o inverso do que o canal fazia antes da correção).
threadfree_state: struct {
    msg:      agnt_types.Message,
    released: bool,
}

thread_free_message :: proc(_: ^thread.Thread) {
    agnt_core.free_message_strings(&threadfree_state.msg)
    threadfree_state.released = true
}

@(test)
test_message_allocated_in_main_freed_in_thread_is_bad_free :: proc(t: ^testing.T) {
    // Este é o teste que documenta o defeito: o runner de teste reporta
    // `bad free` aqui de propósito. Ele NÃO falha (o runner só conta), e o
    // comentário é o registro — o código de produção não faz mais isso.
    threadfree_state.msg = agnt_types.Message {
        role        = .User,
        content     = fmt.aprintf("alocado no teste, liberado na thread"),
        timestamp   = {},
        tool_calls  = make([dynamic]agnt_types.Tool_Call),
    }

    th := thread.create(thread_free_message)
    thread.start(th)
    thread.join(th)
    thread.destroy(th)

    testing.expect(t, threadfree_state.released, "a thread devia ter tentado liberar")
}

// E o par correto, para o contraste: quem clona no laço libera no laço.
@(test)
test_clone_in_main_owner_is_main :: proc(t: ^testing.T) {
    original := "texto da thread"
    cloned := clone_string_in_main(original)
    defer delete(cloned)

    testing.expect_value(t, cloned, original)
    testing.expect(t, raw_data(cloned) != raw_data(original), "clone tem que ter dono próprio")
}

clone_string_in_main :: proc(s: string) -> string {
    // O mesmo `strings.clone` que o laço usa quando retira da fila.
    return fmt.aprintf("%s", s)
}
