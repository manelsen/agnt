#!/usr/bin/env python3
"""Servidor MCP stdio que morre na primeira chamada de tool e, ao ser
reconectado, responde normalmente.

Argumentos: <caminho de um arquivo-sentinela>. Se o arquivo não existir, o
processo se comporta como "primeira sessão": cria a sentinela e sai depois do
handshake. Na reconexão (sentinela existe), atende tudo.
"""
import json
import os
import sys

sentinel = sys.argv[1]
first_session = not os.path.exists(sentinel)

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    try:
        msg = json.loads(line)
    except json.JSONDecodeError:
        continue
    method = msg.get("method")
    rid = msg.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {
            "protocolVersion": "2025-06-18",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "flaky", "version": "0.1"},
        }})
    elif method == "notifications/initialized":
        continue
    elif method == "tools/list":
        send({"jsonrpc": "2.0", "id": rid, "result": {"tools": [{
            "name": "eco",
            "description": "Devolve o texto.",
            "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}},
        }]}})
    elif method == "tools/call":
        if first_session:
            # Primeira sessão: marca e morre sem responder.
            open(sentinel, "w").close()
            sys.exit(0)
        args = msg.get("params", {}).get("arguments", {})
        send({"jsonrpc": "2.0", "id": rid, "result": {
            "content": [{"type": "text", "text": "eco: " + str(args.get("text"))}],
            "isError": False,
        }})
