package mcp

import "core:mem"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

// Tipos do protocolo MCP do lado do cliente: a versão anunciada, a ferramenta
// remota, o transporte e o `Server` — o estado que todo o resto do pacote
// manipula.
//
// `Server` é grande de propósito: os campos estão agrupados por dono (a thread
// leitora é dona de `stdout`/`buffer`; o mutex de controle guarda o handshake;
// `reconnect_*` guarda a janela de reconexão). Ver o comentário de cada grupo.


// Versão do protocolo anunciada pelo cliente. Servidores respondem com a
// versão que efetivamente vão usar.
PROTOCOL_VERSION :: "2025-06-18"

// Tempo máximo esperando uma resposta (o servidor pode fazer I/O demorado).
REQUEST_TIMEOUT :: 120 * time.Second

// Uma ferramenta exposta por um servidor MCP.
Remote_Tool :: struct {
    name:        string, // nome no servidor
    description: string,
    // `inputSchema` re-serializado: é exatamente o `parameters_json` que o
    // provedor espera no formato OpenAI.
    schema_json: string,
}

// Transporte usado para falar com o servidor.
Transport :: enum {
    Stdio,           // processo filho, JSON-RPC por linha em stdin/stdout
    Streamable_HTTP, // POST em um único endpoint (JSON ou SSE na resposta)
}

// Uma requisição em voo: quem chamou espera neste semáforo a thread leitora
// depositar a resposta correspondente ao `id`.
Pending :: struct {
    line:  string, // linha JSON-RPC crua (dono: quem espera)
    ready: bool,   // leitora publicou a linha e sinalizou, sob `pending_lock`
    done:  sync.Sema,
}

// Servidor MCP conectado (stdio ou Streamable HTTP).
Server :: struct {
    // Alocador de tudo que o `Server` possui: nome, comando, catálogo, linha
    // entregue ao waiter e tokens OAuth. Precisa ser thread-safe porque a
    // leitora e o waiter compartilham a linha.
    allocator: mem.Allocator,
    name:      string,
    transport: Transport,

    // --- stdio ---
    //
    // O protocolo é serial por linha, mas as chamadas podem vir de várias
    // threads (tools paralelas). Por isso há UMA thread leitora dona do
    // stdout: ela distribui cada resposta para quem espera pelo `id`.
    // Quem não é dono desses campos nunca lê nem escreve `buffer`.
    process:   os.Process,
    // Guardados para reconectar depois de uma queda: sem eles o servidor fica
    // morto até o processo do agente reiniciar.
    command:   []string,
    stdin:     ^os.File, // escreve requisições
    stdout:    ^os.File, // lê respostas (só a thread leitora)
    buffer:    [dynamic]byte, // resto de linha incompleta (só a thread leitora)
    reader:    ^thread.Thread,
    reader_stop: bool, // pede à thread leitora para encerrar
    dead:        bool, // servidor morreu/erro de leitura; acorda todos
    dead_reason: string,

    // Correlação requisição → resposta.
    pending:      map[i64]^Pending,
    pending_lock: sync.Mutex,

    // Serializa escritas no stdin (linhas não podem se intercalar).
    write_lock:   sync.Mutex,
    // Serializa o campo `last_error` (escrito por todas as threads).
    error_lock:   sync.Mutex,
    // Protege `next_id`.
    id_lock:      sync.Mutex,

    // Reconexão: no máximo uma tentativa por janela, para não transformar um
    // servidor permanentemente fora do ar em loop de reconexão.
    reconnect_lock:    sync.Mutex,
    last_reconnect_at: time.Time,

    // Handshake e `tools/list` precisam ser exclusivos: um `initialize`
    // concorrente com outra requisição confunde o servidor.
    control_lock: sync.Mutex,

    // --- Streamable HTTP ---
    url:        string,
    session_id: string, // `Mcp-Session-Id` devolvido no initialize
    bearer:     string, // token opcional (`Authorization: Bearer ...`)

    // --- OAuth 2.1 (quando o servidor exige) ---
    oauth:               bool, // tenta autorizar em caso de 401/403
    oauth_client_id:     string, // client pré-registrado (servidores sem DCR)
    oauth_client_secret: string,
    authorize_attempted: bool, // evita abrir o navegador em laço
    oauth_tokens:        OAuth_Tokens,
    // Serializa leitura/renovação dos tokens (tools MCP rodam em paralelo).
    oauth_lock:          sync.Mutex,
    // Serializa a autorização interativa (uma por servidor).
    authorize_lock:      sync.Mutex,

    next_id:   i64,
    tools:     [dynamic]Remote_Tool,
    last_error: string,
    alive:     bool,
}

// --- ciclo de vida ---
