package agnt_core

import "core:os"
import "core:fmt"
import "core:strings"

bootstrap_docs := [?]string{
    "AGENTS.md",
    "SOUL.md",
    "TOOLS.md",
    "IDENTITY.md",
    "USER.md",
    "BOOTSTRAP.md",
    "MEMORY.md",
}

bootstrap_memory :: proc(m: ^Memory) -> bool {
    fmt.println("[Bootstrap] Inicializando memória a partir de arquivos .md...")
    
    is_first_run := os.exists("BOOTSTRAP.md")
    
    count := 0
    for doc in bootstrap_docs {
        if memory_load_file(m, doc, .Core) {
            fmt.printf("[Bootstrap] Carregado: %s\n", doc)
            count += 1
        }
    }
    
    fmt.printf("[Bootstrap] %d arquivos carregados na memória Core.\n", count)
    return is_first_run
}
