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
- **Odin Compiler**
- **libsqlite3-dev** (`sudo apt install libsqlite3-dev`)
- **curl**

### Installation
```bash
git clone https://github.com/manelsen/agnt
cd agnt
odin build src -out:agnt
./agnt --setup
```

## 📂 Workspace Structure
Agnt keeps your system clean by isolating its brain in:
- **Config**: `~/.agnt/config/.env`
- **Memory**: `~/.agnt/workspace/`

## 🗺 Roadmap

- [ ] **Semantic Vector Memory**: Integration with `sqlite-vec` for RAG.
- [ ] **Voice Interface**: Audio-to-text and text-to-speech adapters.
- [ ] **Expanded Tools**: Google Calendar integration, Shell execution, and Python Interpreter.
- [ ] **Graph Visualization**: Export mental maps to Obsidian/Logseq.
- [ ] **Multi-Agent Protocol**: Allow Agnt to delegate tasks to other sub-agents.

## ⚖ License
MIT
