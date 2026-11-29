# 🔨 Agnt (Odin)

**Agnt** is a minimalist, autonomous AI agent CLI tool written in the Odin programming language. It follows a modular, hexagonal architecture designed for extreme extensibility, privacy, and efficiency.

## 🚀 Key Features

- **Hexagonal Architecture**: Ports and Adapters for LLM providers and communication channels.
- **Unified Provider**: Connects to ANY OpenAI-compatible API (OpenRouter, Groq, LM Studio, Ollama, Z-AI).
- **Multi-Channel**: Interact via terminal (CLI) or Telegram Bot.
- **Interactive Setup**: Simple onboarding with `--setup` command and model discovery.
- **Hybrid Memory System**:
    - **Static**: Loads context from `.md` files in your workspace (`IDENTITY.md`, `SOUL.md`).
    - **Learned**: Persistent facts stored in a local SQLite database.
    - **Graph (Barabási-style)**: Semantic relations between entities (subject-predicate-object) mapped in SQLite.
- **Agent Tools (Hands)**: Autonomous file I/O and real-time web search/fetch capabilities.

## 🛠 Setup

### Prerequisites
- **Odin Compiler** (dev-2026-11 ou mais recente)
- **libsqlite3** (`sudo apt install libsqlite3-dev`)
- **curl** (usado para falar com o provedor, Telegram e web)

### Installation
```bash
git clone https://github.com/manelsen/agnt
cd agnt
# Build normal
odin build src -out:agnt
# Build otimizado
odin build src -out:agnt -o:speed
strip agnt
./agnt --setup
```

> **Nota:** o Odin usa `clang` no passo de link. Se você só tem `gcc` instalado,
> rode o build com `ODIN_CLANG_PATH=gcc odin build src -out:agnt`.

### Uso

```bash
./agnt              # inicia o agente (CLI; Telegram se TELEGRAM_TOKEN estiver no .env)
./agnt --setup      # configuração interativa
./agnt --help       # ajuda e lista de comandos
./agnt --version    # versão
```

Comandos durante a sessão: `/help`, `/memory`, `/bootstrap`, `/exit`.

O agente também aceita entrada por pipe, o que facilita scripts e testes:

```bash
printf 'liste meus arquivos\n/exit\n' | ./agnt
```

No terminal, a resposta é impressa **enquanto o modelo escreve** (streaming SSE via
`curl -N`). Provedores que ignoram `stream: true` continuam funcionando: o corpo
JSON completo é tratado como fallback.

Defina `AGNT_DEBUG=1` para ver os logs internos de diagnóstico do loop do agente.

## 🔌 MCP (Model Context Protocol)

O Agnt é um **cliente MCP** via stdio: qualquer servidor que fale o protocolo
pode expor ferramentas ao agente, sem código novo.

Configure em `~/.agnt/config/mcp.json` (veja `mcp.example.json`):

```json
{
  "servers": {
    "filesystem": {
      "command": ["npx", "-y", "@modelcontextprotocol/server-filesystem", "/tmp"]
    },
    "google-workspace": {
      "command": ["npx", "-y", "@n24q02m/workspace"],
      "enabled_tools": ["calendar_listEvents", "drive_search"]
    }
  }
}
```

As ferramentas aparecem para o modelo com o prefixo `mcp__<servidor>__<tool>`
(ex.: `mcp__filesystem__read_file`), evitando colisões entre servidores.

- **`enabled_tools`** é opcional e funciona como allowlist. Use sempre que o
  servidor expuser muitas ferramentas: um servidor do Google Workspace chega a
  120 tools, e todos os schemas vão no payload de cada requisição.
- **Falha não bloqueia:** servidor que não sobe é ignorado com aviso no stderr;
  servidor que morre no meio do caminho devolve erro de ferramenta ao modelo.
- **stdio apenas.** Servidores remotos (Streamable HTTP + OAuth, como o Figma
  remoto e o Atlassian oficial) ainda não são suportados; para esses casos use
  a variante self-hosted/stdio, quando existir.

| Ecossistema | Opção stdio |
| --- | --- |
| Google Workspace (Agenda/Drive/Docs) | `@n24q02m/workspace`, `google_workspace_mcp` |
| Jira / Confluence | `mcp-atlassian` (`uvx mcp-atlassian`) |
| Trello | `@delorenj/mcp-server-trello` |
| Sistema de arquivos | `@modelcontextprotocol/server-filesystem` |

## 🧪 Tests

```bash
odin test tests
```

The suite covers HTML extraction, DuckDuckGo result parsing, the SSE streaming
parser, the SQLite memory layer and Web search URL handling — no network needed.
The Odin test runner also reports memory leaks per test (see `tests/README.md`).

## 🖥️ Service Management
Agnt can run as a background service on Linux:
- `agnt service install`: Installs the systemd user service.
- `agnt service uninstall`: Removes the service.
- `agnt service start / stop / restart`: Controls the service.
- `agnt service status`: Checks if the agent is running.

## 📂 Workspace Structure
Agnt keeps your system clean by isolating its brain in:
- **Config**: `~/.agnt/config/.env`
- **Memory**: `~/.agnt/workspace/` (`memory.db`, downloads, offset do Telegram)

### Configuração (`.env`)

| Variável | Descrição |
| --- | --- |
| `OPENAI_COMPATIBLE_API_BASE` | URL de chat completions (ex: `https://api.openai.com/v1/chat/completions`) |
| `OPENAI_COMPATIBLE_API_KEY` | Chave da API |
| `DEFAULT_MODEL` | ID do modelo |
| `TELEGRAM_TOKEN` | Token do bot (ativa o canal Telegram) |
| `TELEGRAM_API_BASE` | Opcional: Bot API próprio (padrão `https://api.telegram.org/bot`) |

## 🗺 Roadmap

- [ ] **Multi-Agent Protocol**: Allow Agnt to delegate tasks to other sub-agents and coordinate complex workflows.
- [ ] **Shell & Python Tools**: Autonomous shell command execution and a sandboxed Python interpreter for data processing.
- [ ] **Semantic Vector Memory**: Integration with `sqlite-vec` for RAG.
- [ ] **Voice Interface**: Audio-to-text and text-to-speech adapters.
- [ ] **Graph Visualization**: Export mental maps to Obsidian/Logseq.

## ⚖ License
MIT
