# GEMINI.md - Project Context: Agnt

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
The agent requires API keys to interact with services.

- **`.env` File Support:** The project automatically loads variables from a `.env` file in the root directory.
- **`ZAI_API_KEY`**: Required for the LLM provider.
- **`TELEGRAM_TOKEN`**: If provided, the agent will use the Telegram channel instead of the CLI.

## Development Conventions
- **Mandatory Compilation:** After ANY code modification, you MUST run `odin build src` to verify and fix compilation errors immediately. Never assume a change is correct without verification from the compiler.
- **Configuration Management:** Use the `config` package to access environment variables. It prioritizes values from the `.env` file and falls back to system environment variables.
- **Memory Management:** Be mindful of Odin's manual memory management. Ensure that `[dynamic]` arrays and cloned strings are appropriately handled (using `defer delete()` where applicable).
- **Provider Implementation:** The Z-AI provider currently uses `os.process_exec` to call `curl`. When adding new providers, prefer native Odin libraries if available, or maintain this pattern if external dependencies like `curl` are acceptable.
- **Odin Conventions:** Follow standard Odin naming conventions (snake_case for procedures and variables, PascalCase for types).
