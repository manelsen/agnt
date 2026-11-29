#!/usr/bin/env python3
"""Servidor MCP Streamable HTTP mínimo, só para testes.

- POST /mcp recebe JSON-RPC.
- initialize devolve `Mcp-Session-Id` e responde em application/json.
- tools/list e tools/call respondem em text/event-stream (com um evento de
  notificação antes), exercitando os dois caminhos de resposta.
- Requisição sem o session id correto => 400.
- DELETE /mcp encerra a sessão.
"""
import json
import sys
import uuid
from http.server import BaseHTTPRequestHandler, HTTPServer

SESSION = {}

TOOLS = [
    {
        "name": "echo",
        "description": "Ecoa o texto recebido",
        "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"],
        },
    },
    {
        "name": "soma",
        "description": "Soma dois números",
        "inputSchema": {
            "type": "object",
            "properties": {"a": {"type": "number"}, "b": {"type": "number"}},
            "required": ["a", "b"],
        },
    },
]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _json(self, obj, sid=None):
        body = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        if sid:
            self.send_header("Mcp-Session-Id", sid)
        self.end_headers()
        self.wfile.write(body)

    def _sse(self, messages):
        chunks = []
        # notificação (sem id) antes da resposta: o cliente deve ignorá-la
        chunks.append("event: message\ndata: %s\n\n" % json.dumps(
            {"jsonrpc": "2.0", "method": "notifications/progress",
             "params": {"progress": 0, "total": 1}}))
        for msg in messages:
            chunks.append("event: message\ndata: %s\n\n" % json.dumps(msg))
        body = "".join(chunks).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if self.path != "/mcp":
            self.send_error(404)
            return
        length = int(self.headers.get("Content-Length", 0))
        msg = json.loads(self.rfile.read(length) or b"{}")
        method = msg.get("method")
        rid = msg.get("id")

        if method == "initialize":
            sid = uuid.uuid4().hex
            SESSION["id"] = sid
            # Protocol version precisa ser ecoada pelo servidor.
            self._json({
                "jsonrpc": "2.0", "id": rid,
                "result": {
                    "protocolVersion": msg["params"].get("protocolVersion", "2025-06-18"),
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "fake-http", "version": "0.1"},
                },
            }, sid)
            return

        if SESSION.get("id") and self.headers.get("Mcp-Session-Id") != SESSION["id"]:
            self.send_error(400, "sessao invalida")
            return

        if method == "notifications/initialized":
            self.send_response(202)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if method == "tools/list":
            self._sse([{"jsonrpc": "2.0", "id": rid, "result": {"tools": TOOLS}}])
            return

        if method == "tools/call":
            params = msg.get("params") or {}
            name = params.get("name")
            args = params.get("arguments") or {}
            if name == "echo":
                text = args.get("text", "")
                self._sse([{"jsonrpc": "2.0", "id": rid, "result": {
                    "content": [{"type": "text", "text": "echo: " + str(text)}]}}])
                return
            if name == "soma":
                total = args.get("a", 0) + args.get("b", 0)
                self._sse([{"jsonrpc": "2.0", "id": rid, "result": {
                    "content": [{"type": "text", "text": str(total)}]}}])
                return
            self._sse([{"jsonrpc": "2.0", "id": rid, "error": {
                "code": -32602, "message": "ferramenta desconhecida: %s" % name}}])
            return

        self._json({"jsonrpc": "2.0", "id": rid,
                    "error": {"code": -32601, "message": "metodo nao suportado: %s" % method}})

    def do_DELETE(self):
        with open("/tmp/fake_http_mcp_delete.log", "a") as f:
            f.write("DELETE session=%s\n" % self.headers.get("Mcp-Session-Id"))
        SESSION.clear()
        self.send_response(204)
        self.send_header("Content-Length", "0")
        self.end_headers()


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 3845
    print("fake http mcp em %d" % port, flush=True)
    HTTPServer(("127.0.0.1", port), Handler).serve_forever()
