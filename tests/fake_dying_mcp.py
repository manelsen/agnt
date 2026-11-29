#!/usr/bin/env python3
"""Servidor MCP stdio que responde o handshake + tools/list e então morre.

Usado para testar que quem espera resposta não trava para sempre quando o
processo do servidor desaparece.
"""
import json
import sys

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
            "serverInfo": {"name": "dying", "version": "0.1"},
        }})
    elif method == "notifications/initialized":
        continue
    elif method == "tools/list":
        send({"jsonrpc": "2.0", "id": rid, "result": {"tools": [{
            "name": "qualquer",
            "description": "não responde",
            "inputSchema": {"type": "object"},
        }]}})
    # Qualquer outra requisição: sai sem responder.
    sys.exit(0)
