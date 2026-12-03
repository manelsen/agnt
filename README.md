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
- **Odin Compiler** (dev-2026-12 ou mais recente)
- **C compiler + CMake** para construir as dependências vendorizadas
- **musl-tools** apenas para o binário 100% estático

SQLite e mbedTLS são compilados a partir de `vendor/`; não é necessário
`libsqlite3-dev` nem OpenSSL em runtime.

### Installation
```bash
git clone https://github.com/manelsen/agnt
cd agnt
./scripts/build-deps.sh          # mbedTLS + SQLite para glibc (dev/testes)
odin build src -out:agnt
./agnt --setup

# Binário único, estático (musl): build/agnt-static
./scripts/build-static.sh
```

O build estático usa mbedTLS 3.x, SQLite amalgamation e musl; detalhes em
[`docs/build-estatico.md`](docs/build-estatico.md).

Para um build otimizado em glibc:

```bash
odin build src -out:agnt -o:speed
strip agnt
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
cliente HTTP/1.1 em processo). Provedores que ignoram `stream: true` continuam funcionando: o corpo
JSON completo é tratado como fallback.

Defina `AGNT_DEBUG=1` para ver os logs internos de diagnóstico do loop do agente.

## 🔌 MCP (Model Context Protocol)

O Agnt é um **cliente MCP** e fala os dois transportes do protocolo:
**stdio** (processo filho) e **Streamable HTTP** (POST em um endpoint único),
com **OAuth 2.1** para os servidores que exigem autorização.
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
- `oauth` — opcional (`true`), autoriza via OAuth 2.1 quando o servidor devolve
  `401`/`403`. Veja [OAuth 2.1](#oauth-21) abaixo.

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
- **OAuth 2.1 completo** para servidores remotos (Figma remoto, Atlassian
  oficial, Google). O Figma desktop, em `http://127.0.0.1:3845/mcp`, não exige
  auth e funciona sem nenhuma configuração extra.
- **HTTP em processo:** as chamadas usam o cliente HTTP/1.1 próprio (TLS via
  mbedTLS estático, com CA embutida e verificação estrita de hostname), sem
  subprocesso externo.

| Ecossistema | Transporte | Opção |
| --- | --- | --- |
| Figma (desktop) | HTTP | `http://127.0.0.1:3845/mcp` (sem auth) |
| Figma (remoto) | HTTP + OAuth | `https://mcp.figma.com/mcp` (exige `oauth_client_id` do catálogo Figma) |
| Google Workspace (Agenda/Drive/Docs) | stdio | `google-workspace-mcp` (`taylorwilsdon/google_workspace_mcp`) |
| Jira / Confluence | stdio | `mcp-atlassian` (`uvx mcp-atlassian`) |
| Trello | stdio | `@delorenj/mcp-server-trello` |
| Sistema de arquivos | stdio | `@modelcontextprotocol/server-filesystem` |
| Atlassian oficial | HTTP + OAuth | `https://mcp.atlassian.com/v2/mcp` (`"oauth": true`) |

### OAuth 2.1

Servidores MCP remotos normalmente exigem OAuth. Com `"oauth": true`, o Agnt
segue a especificação de autorização do MCP de ponta a ponta:

1. **Descoberta.** `401` com `WWW-Authenticate: Bearer resource_metadata="..."`
   → Resource Metadata (RFC 9728) → Authorization Server Metadata (RFC 8414 /
   OIDC discovery). Se o servidor não publicar nada, os endpoints
   convencionais (`/authorize`, `/token`) são derivados do issuer.
2. **Registro do cliente.** Registro dinâmico (RFC 7591) quando anunciado;
   caso contrário usa `oauth_client_id`/`oauth_client_secret` do `mcp.json`.
3. **Autorização.** Authorization Code + **PKCE S256**, `resource` indicador
   (RFC 8707) e `state` verificado. A URL é aberta no navegador
   (`xdg-open`/`open`) e o redirect chega em `http://127.0.0.1:33418/callback`.
4. **Tokens.** Guardados em `~/.agnt/config/oauth.json` com permissão `0600`.
   Antes de cada requisição o access token é renovado por `refresh_token`
   quando faltam menos de 60 s; se o refresh falhar, o Agnt pede autorização
   de novo — uma vez por execução, nunca em laço.

```json
{
  "servers": {
    "figma-remoto": {
      "url": "https://mcp.figma.com/mcp",
      "oauth": true
    },
    "atlassian": {
      "url": "https://mcp.atlassian.com/v2/mcp",
      "oauth": true,
      "enabled_tools": ["getJiraIssue", "searchJiraIssuesUsingJql"]
    }
  }
}
```

Servidores que **não** aceitam registro dinâmico (o caso do Figma remoto, que
só autoriza clientes do catálogo MCP) precisam de um client declarado:

```json
{
  "servers": {
    "figma-remoto": {
      "url": "https://mcp.figma.com/mcp",
      "oauth": true,
      "oauth_client_id": "...",
      "oauth_client_secret": "..."
    }
  }
}
```

Variáveis úteis: `AGNT_CONFIG_DIR` (troca `~/.agnt/config`),
`AGNT_OAUTH_CALLBACK_PORT` (porta do callback, padrão `33418`),
`AGNT_OAUTH_TIMEOUT` (segundos esperando a autorização, padrão `300`) e
`AGNT_OAUTH_BROWSER` (comando que recebe a URL, no lugar de `xdg-open`).
Para revogar o acesso, apague a entrada do servidor em
`~/.agnt/config/oauth.json`.

## 🧪 Tests

```bash
./scripts/build-deps.sh   # uma vez, ou quando mudar vendor/
odin test tests
```

The suite covers session persistence and the scheduler (see "Agente como
processo" below), HTML extraction, DuckDuckGo result parsing, the SSE streaming
parser, the SQLite memory layer, Web search URL handling and the MCP client
(JSON-RPC, config, prefixing, stdio and Streamable HTTP transports, plus the
full OAuth 2.1 flow) — no network needed: the MCP tests spawn local fake
servers (`tests/fake_stdio_mcp.py`, `tests/fake_http_mcp.py`,
`tests/fake_oauth_mcp.py`).
The Odin test runner also reports memory leaks per test (see `tests/README.md`).

## ⏰ Agente como processo (sessão, agenda, gatilho)

O agente não precisa mais de alguém digitando para existir.

- **Sessão persistida** — `~/.agnt/session.json` (modo `600`), gravado no fim de
  cada turno e retomado na partida. Turno interrompido no meio das tools tem o
  rabo inválido descartado, porque é ele que a API recusa.
- **Agenda** — `~/.agnt/schedule.json`, recarregado sem reiniciar:

  ```json
  {"jobs": [
    {"id": "resumo", "prompt": "resume o dia", "every_seconds": 86400, "enabled": true},
    {"id": "manha",  "prompt": "bom dia",      "at_hhmm": "09:00",     "enabled": true}
  ]}
  ```

  Atraso grande não vira rajada: há uma janela de recuperação
  (`AGNT_SCHEDULE_GRACE`, padrão 3600 s) e o pulo aparece no log com o motivo.
- **Gatilho HTTP** — `POST http://127.0.0.1:33419/hook` acorda o agente com o
  texto do corpo (responde `202` e enfileira). `AGNT_HOOK_TOKEN` é
  **obrigatório**: sem ele o servidor não sobe, porque um endpoint local aberto
  é um shell remoto disfarçado. `AGNT_HOOK_PORT` muda a porta.

As três fontes entram no **mesmo** laço (`agent_loop`), então não há dois turnos
escrevendo na mesma conversa. Detalhes e provas: `docs/agente-como-processo.md`.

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
- **Estado**: `~/.agnt/session.json` (conversa) e `~/.agnt/schedule.json` (agenda)

### Configuração (`.env`)

| Variável | Descrição |
| --- | --- |
| `OPENAI_COMPATIBLE_API_BASE` | URL de chat completions (ex: `https://api.openai.com/v1/chat/completions`) |
| `OPENAI_COMPATIBLE_API_KEY` | Chave da API |
| `DEFAULT_MODEL` | ID do modelo |
| `TELEGRAM_TOKEN` | Token do bot (ativa o canal Telegram) |
| `TELEGRAM_API_BASE` | Opcional: Bot API próprio (padrão `https://api.telegram.org/bot`) |
| `AGNT_HOOK_TOKEN` | Token do `POST /hook`; sem ele o gatilho HTTP fica desligado |
| `AGNT_HOOK_PORT` | Opcional: porta do gatilho (padrão `33419`, só `127.0.0.1`) |
| `AGNT_SCHEDULE_GRACE` | Opcional: janela de recuperação da agenda em segundos (padrão `3600`) |

## 🗺 Roadmap

- [ ] **Multi-Agent Protocol**: Allow Agnt to delegate tasks to other sub-agents and coordinate complex workflows.
- [ ] **Shell & Python Tools**: Autonomous shell command execution and a sandboxed Python interpreter for data processing.
- [ ] **Semantic Vector Memory**: Integration with `sqlite-vec` for RAG.
- [ ] **Voice Interface**: Audio-to-text and text-to-speech adapters.
- [ ] **Graph Visualization**: Export mental maps to Obsidian/Logseq.

## ⚖ License
MIT
