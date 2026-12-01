package mcp

import "core:sys/posix"

// SIGPIPE ignorado (Linux): escrever em pipe de processo morto vira EPIPE em
// vez de matar o agente.

// Ignora SIGPIPE no processo.
//
// Sem isso, escrever no stdin de um servidor que já morreu mata o agente
// inteiro (saída 141) em vez de devolver um erro de tool. Chamado uma vez na
// inicialização do cliente MCP.
ignore_sigpipe :: proc() {
    _ = posix.sigignore(.SIGPIPE)
}
