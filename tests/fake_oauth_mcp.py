#!/usr/bin/env python3
"""Servidor MCP Streamable HTTP protegido por OAuth 2.1, para testes.

Fluxo completo, tudo em 127.0.0.1:
  * POST /mcp sem token          -> 401 + WWW-Authenticate com resource_metadata
  * GET  /.well-known/oauth-protected-resource[/mcp] -> authorization_servers
  * GET  /oauth/.well-known/oauth-authorization-server -> endpoints
  * POST /oauth/register         -> registro dinâmico (client_id)
  * GET  /oauth/authorize        -> redireciona para redirect_uri?code=...&state=...
  * POST /oauth/token            -> access_token/refresh_token (valida PKCE)
  * POST /mcp com Bearer válido  -> JSON-RPC normal
  * POST /mcp com token expirado -> 401 (força refresh)
Roda na porta 3849 por padrão; `session log` fica em /tmp/fake_oauth_log.json.
"""
import base64
import hashlib
import json
import sys
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 3849
# `--no-dcr`: como o Figma remoto — nada de registro dinâmico, só o client
# pré-registrado "figma-client" (o mesmo que mcp.json declara).
NO_DCR = "--no-dcr" in sys.argv
# `--device`: anuncia e implementa o device flow (RFC 8628), como fazem os
# authorization servers que suportam login em outro dispositivo.
DEVICE = "--device" in sys.argv
PREREGISTERED = "figma-client"
BASE = "http://127.0.0.1:%d" % PORT
ISSUER = BASE + "/oauth"
LOG_PATH = "/tmp/fake_oauth_log.json"

STATE = {
    "clients": {},       # client_id -> {"redirect_uris": [...], "secret": None}
    "codes": {},         # code -> {"challenge":..., "client_id":..., "redirect_uri":...}
    "tokens": {},        # access_token -> {"client_id":..., "expires": bool}
    "refresh": {},       # refresh_token -> client_id
    "expired": set(),    # access tokens marcados como expirados
    "device_codes": {},  # device_code -> {"approved": bool} (device flow)
    "log": [],
}
if NO_DCR:
    STATE["clients"][PREREGISTERED] = {"redirect_uris": [], "name": "pre-registrado"}

TOOLS = [{
    "name": "quem_sou_eu",
    "description": "Diz qual token está sendo usado",
    "inputSchema": {"type": "object", "properties": {}},
}]


def log(event, **kw):
    STATE["log"].append(dict(event=event, **kw))
    with open(LOG_PATH, "w") as f:
        json.dump(STATE["log"], f, indent=1)


def b64url(raw):
    return base64.urlsafe_b64encode(raw).decode().rstrip("=")


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, status, body=b"", ctype="application/json", headers=None):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _json(self, status, obj, headers=None):
        self._send(status, json.dumps(obj).encode(), "application/json", headers)

    def _bearer_ok(self):
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Bearer "):
            return False, None
        token = auth[7:]
        if token not in STATE["tokens"]:
            return False, token
        if token in STATE["expired"]:
            return False, token
        return True, token

    # ---- MCP ----
    def do_POST(self):
        path = self.path.split("?")[0]

        if path == "/oauth/device" and DEVICE:
            length = int(self.headers.get("Content-Length", 0))
            form = urllib.parse.parse_qs(self.rfile.read(length).decode())
            code = "dev-" + uuid.uuid4().hex
            STATE["device_codes"][code] = {"approved": False}
            STATE["device_approved"] = False
            log("device_authorization", client_id=form.get("client_id", [""])[0])
            return self._json(200, {
                "device_code": code,
                "user_code": "ABCD-1234",
                "verification_uri": BASE + "/oauth/device/verify",
                "expires_in": 60,
                "interval": 1,
            })
        if path == "/mcp":
            return self._mcp_post()
        if path == "/oauth/token":
            return self._token()
        if path == "/oauth/register":
            return self._register()
        self.send_error(404)

    def _mcp_post(self):
        ok, token = self._bearer_ok()
        if not ok:
            log("unauthorized", token=token)
            metadata = BASE + "/.well-known/oauth-protected-resource/mcp"
            self.send_response(401)
            self.send_header(
                "WWW-Authenticate",
                'Bearer error="invalid_token", resource_metadata="%s"' % metadata,
            )
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        length = int(self.headers.get("Content-Length", 0))
        msg = json.loads(self.rfile.read(length) or b"{}")
        method, rid = msg.get("method"), msg.get("id")

        if method == "initialize":
            sid = uuid.uuid4().hex
            self._json(200, {"jsonrpc": "2.0", "id": rid, "result": {
                "protocolVersion": "2025-06-18",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "fake-oauth", "version": "0.1"},
            }}, {"Mcp-Session-Id": sid})
            return
        if method == "notifications/initialized":
            self._send(202, b"")
            return
        if method == "tools/list":
            self._json(200, {"jsonrpc": "2.0", "id": rid, "result": {"tools": TOOLS}})
            return
        if method == "tools/call":
            self._json(200, {"jsonrpc": "2.0", "id": rid, "result": {
                "content": [{"type": "text", "text": "token=%s" % token[:12]}]}})
            return
        self._json(200, {"jsonrpc": "2.0", "id": rid,
                         "error": {"code": -32601, "message": "nao suportado"}})

    # ---- OAuth ----
    def _register(self):
        if NO_DCR:
            log("register_refused")
            return self._json(404, {"error": "not_found"})
        length = int(self.headers.get("Content-Length", 0))
        req = json.loads(self.rfile.read(length) or b"{}")
        client_id = "client-" + uuid.uuid4().hex[:12]
        STATE["clients"][client_id] = {
            "redirect_uris": req.get("redirect_uris", []),
            "name": req.get("client_name"),
        }
        log("register", client_id=client_id, redirect_uris=req.get("redirect_uris"))
        self._json(201, {"client_id": client_id, "redirect_uris": req.get("redirect_uris", [])})

    def _token(self):
        # Antes de tudo: device flow (RFC 8628).
        length0 = int(self.headers.get("Content-Length", 0))
        raw0 = self.rfile.read(length0).decode()
        form0 = urllib.parse.parse_qs(raw0)

        if form0.get("grant_type", [""])[0] == "urn:ietf:params:oauth:grant-type:device_code":
            device_code = form0.get("device_code", [""])[0]
            entry = STATE["device_codes"].get(device_code)
            if entry is None:
                return self._json(400, {"error": "invalid_grant"})
            if not STATE["device_approved"]:
                # "pendente": o cliente deve continuar o polling.
                return self._json(400, {"error": "authorization_pending"})
            access = "devtok-" + uuid.uuid4().hex
            STATE["tokens"][access] = {"client_id": "device", "expires": False}
            log("device_grant", token=access[:12])
            return self._json(200, {
                "access_token": access,
                "token_type": "Bearer",
                "expires_in": 3600,
                "refresh_token": "devref-" + uuid.uuid4().hex,
            })
        return self._token_inner(form0)

    def _token_inner(self, form):
        grant = form.get("grant_type", [""])[0]

        if grant == "authorization_code":
            code = form.get("code", [""])[0]
            verifier = form.get("code_verifier", [""])[0]
            entry = STATE["codes"].pop(code, None)
            if entry is None:
                return self._json(400, {"error": "invalid_grant"})
            # PKCE S256 obrigatório.
            digest = hashlib.sha256(verifier.encode()).digest()
            if b64url(digest) != entry["challenge"]:
                log("pkce_failed")
                return self._json(400, {"error": "invalid_grant", "error_description": "PKCE invalido"})
            return self._issue(entry["client_id"], grant="authorization_code")

        if grant == "refresh_token":
            refresh = form.get("refresh_token", [""])[0]
            client_id = STATE["refresh"].get(refresh)
            if client_id is None:
                return self._json(400, {"error": "invalid_grant"})
            log("refresh", client_id=client_id)
            return self._issue(client_id, grant="refresh_token")

        self._json(400, {"error": "unsupported_grant_type"})

    def _issue(self, client_id, grant):
        access = "at-" + uuid.uuid4().hex
        refresh = "rt-" + uuid.uuid4().hex
        STATE["tokens"][access] = {"client_id": client_id}
        STATE["refresh"][refresh] = client_id
        log("issue", client_id=client_id, grant=grant, access=access)
        self._json(200, {
            "access_token": access,
            "refresh_token": refresh,
            "token_type": "Bearer",
            "expires_in": 3600,
            "scope": "mcp:connect",
        })

    def do_GET(self):
        path, _, query = self.path.partition("?")
        params = urllib.parse.parse_qs(query)

        if path in ("/.well-known/oauth-protected-resource",
                    "/.well-known/oauth-protected-resource/mcp"):
            log("resource_metadata")
            return self._json(200, {
                "resource": BASE + "/mcp",
                "authorization_servers": [ISSUER],
                "bearer_methods_supported": ["header"],
            })

        if path == "/oauth/.well-known/oauth-authorization-server":
            log("auth_server_metadata")
            metadata = {
                "issuer": ISSUER,
                "authorization_endpoint": ISSUER + "/authorize",
                "token_endpoint": ISSUER + "/token",
            }
            if not NO_DCR:
                metadata["registration_endpoint"] = ISSUER + "/register"
            if DEVICE:
                metadata["device_authorization_endpoint"] = ISSUER + "/device"
            return self._json(200, dict(metadata, **{
                "scopes_supported": ["mcp:connect"],
                "code_challenge_methods_supported": ["S256"],
            }))

        if path == "/oauth/authorize":
            client_id = params.get("client_id", [""])[0]
            redirect_uri = params.get("redirect_uri", [""])[0]
            state = params.get("state", [""])[0]
            challenge = params.get("code_challenge", [""])[0]
            if client_id not in STATE["clients"] or not redirect_uri:
                return self._json(400, {"error": "invalid_client"})
            code = "code-" + uuid.uuid4().hex
            STATE["codes"][code] = {
                "challenge": challenge,
                "client_id": client_id,
                "redirect_uri": redirect_uri,
            }
            log("authorize", client_id=client_id, resource=params.get("resource", [""])[0])
            location = "%s?code=%s&state=%s" % (redirect_uri, code, state)
            self.send_response(302)
            self.send_header("Location", location)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if path == "/oauth/device" and DEVICE:
            return self._json(404, {"error": "use POST"})

        if path == "/oauth/control/device/approve":
            # "O usuário digitou o código em outro dispositivo."
            STATE["device_approved"] = True
            log("device_approved")
            return self._json(200, {"approved": True})

        if path == "/oauth/control/expire":
            for token in list(STATE["tokens"]):
                STATE["expired"].add(token)
            log("expire_all", count=len(STATE["tokens"]))
            return self._json(200, {"expired": len(STATE["tokens"])})

        if path == "/oauth/control/log":
            return self._json(200, STATE["log"])

        self.send_error(404)


if __name__ == "__main__":
    print("fake oauth mcp em %d" % PORT, flush=True)
    HTTPServer(("127.0.0.1", PORT), H).serve_forever()
