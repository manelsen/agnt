# GEMINI.md - Project Context: Agnt 🔨

## Project Overview
**Agnt** is a minimalist AI agent CLI tool written in the Odin programming language. It follows a modular, hexagonal (ports and adapters) architecture, designed to be extensible for different communication channels and AI backend providers.

- **Main Technologies:** Odin, Z-AI (LLM), Hexagonal Architecture.
- **Core Purpose:** Provide a simple, extensible CLI agent that interacts with LLMs.

## Architecture
The project is structured to decouple core logic from external dependencies:

- **`src/agnt_core/`**: Contains the central agent logic, including the `Agent` struct and the main execution loop.
- **`src/agnt_ports/`**: Defines the interfaces (ports) for `Channel` (I/O) and `Provider` (LLM backend).
- **`src/agnt_types/`**: Defines the fundamental data structures used throughout the project, such as `Message`, `Session`, and `Role`.
- **`src/adapters/`**: Houses concrete implementations of the ports.
    - `channels/cli.odin`: Implements a basic terminal-based interaction loop.
    - `providers/z_ai.odin`: Implements the connection to the Z-AI LLM provider using `curl`.
- **`src/main.odin`**: The application's entry point, responsible for initialization and starting the agent loop.

## Building and Running
As an Odin project, it is managed using the `odin` compiler.

### Prerequisites
- **Odin Compiler:** Must be installed and available in your PATH.
- **Curl:** The default AI provider implementation requires `curl` for making API requests.

### Commands
- **Build:**
  ```bash
  odin build src -out:agnt
  ```
- **Run (Development):**
  ```bash
  odin run src
  ```
- **Tests:**
  *Currently, no automated tests are identified in the source directory.*

## Configuration
The agent manages settings and state in a centralized location:

- **Global Config Path:** `~/.agnt/config/` (contains `.env`).
- **Workspace Path:** `~/.agnt/workspace/` (contains memory files like `IDENTITY.md`, `SOUL.md`, and `BOOTSTRAP.md`).
- **Local Override:** A `.env` file in the project root will still override global settings.

## Development Conventions
- **Mandatory Compilation:** After ANY code modification, you MUST run `odin build src` to verify and fix compilation errors immediately. Never assume a change is correct without verification from the compiler.
- **Configuration Management:** Use the `config` package to access environment variables. Use `config.get_config_path()` and `config.get_workspace_path()` to interact with these directories.
- **Memory Management:** Be mindful of Odin's manual memory management. Ensure that `[dynamic]` arrays and cloned strings are appropriately handled (using `defer delete()` where applicable).
- **Provider Implementation:** The Z-AI provider currently uses `os.process_exec` to call `curl`. When adding new providers, prefer native Odin libraries if available, or maintain this pattern if external dependencies like `curl` are acceptable.
- **Odin Conventions:** Follow standard Odin naming conventions (snake_case for procedures and variables, PascalCase for types).
