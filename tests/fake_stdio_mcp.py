#!/usr/bin/env python3
"""Servidor MCP mínimo em stdio, para testes de integração."""
import json, sys, os

TOOLS = [
    {
        "name": "echo",
        "description": "Devolve o texto recebido.",
        "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]},
    },
    {
        "name": "add",
        "description": "Soma dois números.",
        "inputSchema": {"type": "object", "properties": {"a": {"type": "number"}, "b": {"type": "number"}}, "required": ["a", "b"]},
    },
    {
        "name": "boom",
        "description": "Sempre falha (isError).",
        "inputSchema": {"type": "object", "properties": {}},
    },
]

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception:
            send({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "parse error"}})
            continue

        method = msg.get("method")
        mid = msg.get("id")

        # Ruído no stdout: o cliente precisa ignorar linhas que não são JSON-RPC.
        if method == "initialize" and os.environ.get("FAKE_MCP_NOISE"):
            sys.stdout.write("log perdido: inicializando\n")
            sys.stdout.flush()

        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {
                "protocolVersion": "2025-06-18",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "fake-mcp", "version": "1.0"},
            }})
        elif method == "notifications/initialized":
            pass
        elif method == "tools/list":
            # Paginação: duas páginas quando FAKE_MCP_PAGES=1
            if os.environ.get("FAKE_MCP_PAGES"):
                cursor = (msg.get("params") or {}).get("cursor")
                if cursor is None:
                    send({"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS[:2], "nextCursor": "pag2"}})
                else:
                    send({"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS[2:]}})
            else:
                send({"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS}})
        elif method == "tools/call":
            params = msg.get("params") or {}
            name = params.get("name")
            args = params.get("arguments") or {}
            if name == "echo":
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "content": [{"type": "text", "text": "echo: " + str(args.get("text"))}],
                    "isError": False,
                }})
            elif name == "add":
                try:
                    total = float(args["a"]) + float(args["b"])
                except Exception:
                    send({"jsonrpc": "2.0", "id": mid, "result": {
                        "content": [{"type": "text", "text": "argumentos inválidos"}], "isError": True,
                    }})
                    continue
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "content": [{"type": "text", "text": "soma=%g" % total}], "isError": False,
                }})
            elif name == "boom":
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "content": [{"type": "text", "text": "explodiu de propósito"}], "isError": True,
                }})
            else:
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "tool inexistente"}})
        elif mid is not None:
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "method not found"}})

if __name__ == "__main__":
    main()
