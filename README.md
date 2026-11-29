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

O Agnt é um **cliente MCP** e fala os dois transportes do protocolo:
**stdio** (processo filho) e **Streamable HTTP** (POST em um endpoint único).
Qualquer servidor que fale o protocolo pode expor ferramentas ao agente, sem
código novo.

Configure em `~/.agnt/config/mcp.json` (veja `mcp.example.json`):

```json
{
  "servers": {
    "filesystem": {
      "command": ["npx", "-y", "@modelcontextprotocol/server-filesystem", "/tmp"]
    },
    "google-workspace": {
      "command": ["uvx", "google-workspace-mcp"],
      "enabled_tools": ["calendar_listEvents", "drive_search"]
    },
    "figma": {
      "url": "http://127.0.0.1:3845/mcp"
    }
  }
}
```

Cada servidor declara **exatamente um** dos dois campos, e o transporte é
deduzido daí:

- `command` — argv completo do processo, JSON-RPC por linha em stdin/stdout.
- `url` — endpoint Streamable HTTP. A resposta pode vir como `application/json`
  ou como `text/event-stream`; o cliente escolhe pelo `Content-Type`, guarda o
  `Mcp-Session-Id` devolvido no `initialize` e o reenvia em toda requisição, e
  encerra a sessão com `DELETE` ao sair.
- `bearer` — opcional, envia `Authorization: Bearer <token>` no transporte HTTP.

```json
{
  "servers": {
    "figma-desktop": { "url": "http://127.0.0.1:3845/mcp" },
    "remoto": {
      "url": "https://servidor.exemplo/mcp",
      "bearer": "seu-token",
      "enabled_tools": ["buscar"]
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
- **OAuth ainda não é suportado.** Servidores Streamable HTTP que exigem
  autorização interativa (Figma remoto, Atlassian oficial) devolvem `401`/`403`
  e o cliente reporta o erro sem derrubar o agente; use `bearer` para tokens
  estáticos. O **Figma desktop**, em `http://127.0.0.1:3845/mcp`, não exige auth
  e funciona direto.
- **HTTP sem dependência extra:** as chamadas usam `curl` (mesmo caminho do
  provedor), com `--max-time 60` por requisição.

| Ecossistema | Transporte | Opção |
| --- | --- | --- |
| Figma (desktop) | HTTP | `http://127.0.0.1:3845/mcp` (sem auth) |
| Figma (remoto) | HTTP + OAuth | `https://mcp.figma.com/mcp` (exige client do catálogo Figma) |
| Google Workspace (Agenda/Drive/Docs) | stdio | `google-workspace-mcp` (`taylorwilsdon/google_workspace_mcp`) |
| Jira / Confluence | stdio | `mcp-atlassian` (`uvx mcp-atlassian`) |
| Trello | stdio | `@delorenj/mcp-server-trello` |
| Sistema de arquivos | stdio | `@modelcontextprotocol/server-filesystem` |
| Atlassian oficial | HTTP + OAuth | `https://mcp.atlassian.com/v2/mcp` |

## 🧪 Tests

```bash
odin test tests
```

The suite covers HTML extraction, DuckDuckGo result parsing, the SSE streaming
parser, the SQLite memory layer, Web search URL handling and the MCP client
(JSON-RPC, config, prefixing, stdio and Streamable HTTP transports) — no network
needed: the MCP tests spawn local fake servers (`tests/fake_stdio_mcp.py`,
`tests/fake_http_mcp.py`).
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
