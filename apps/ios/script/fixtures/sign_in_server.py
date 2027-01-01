"""An MCP server that wants an OAuth sign-in, for script/test_sign_in.sh, with
the stand-in model of composer_model.py, which calls it when asked to
"look it up":

    python3 apps/ios/script/fixtures/sign_in_server.py 60971 cert.pem key.pem

The model, the MCP server and its authorization server are on that port over
HTTP. The page a person approves on is on the next port over HTTPS, which an
authorization page must use; test_sign_in.sh makes the simulator trust it.
Codes work once, and only with the verifier of the request they were given
for. Any address under /mcp/ works, so a run can have one Kit has no
credentials for. Nothing secret is printed.
"""
import base64
import hashlib
import json
import secrets
import ssl
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlencode, urlsplit

import composer_model

PORT = int(sys.argv[1])
HTTP, PAGE = f"http://127.0.0.1:{PORT}", f"https://localhost:{PORT + 1}"
codes, tokens = {}, set()


def reply(handler, status, value=None, kind="application/json", **headers):
    body = b"" if value is None else value.encode() if isinstance(value, str) else json.dumps(value).encode()
    handler.send_response(status)
    for name, header in headers.items():
        handler.send_header(name.replace("_", "-"), header)
    handler.send_header("Content-Type", kind)
    handler.send_header("Content-Length", str(len(body)))
    handler.end_headers()
    handler.wfile.write(body)


class Services(composer_model.Handler):
    def do_GET(self):
        resource = self.path.removeprefix("/.well-known/oauth-protected-resource")
        if resource.startswith("/mcp/"):
            return reply(self, 200, {"resource": HTTP + resource, "authorization_servers": [HTTP]})
        if self.path.startswith("/.well-known/oauth-authorization-server"):
            return reply(self, 200, {
                "issuer": HTTP, "authorization_endpoint": PAGE + "/authorize", "token_endpoint": HTTP + "/token",
                "registration_endpoint": HTTP + "/register", "response_types_supported": ["code"],
                "grant_types_supported": ["authorization_code"], "code_challenge_methods_supported": ["S256"],
                "token_endpoint_auth_methods_supported": ["none"]})
        reply(self, 405 if self.path.startswith("/mcp/") else 404)

    def do_POST(self):
        if self.path.endswith("/responses"):
            return super().do_POST()
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path == "/register":
            client = json.loads(body)
            return reply(self, 201, {"client_id": "kit-test", "redirect_uris": client["redirect_uris"],
                                     "token_endpoint_auth_method": "none"})
        if self.path == "/token":
            form = {name: values[0] for name, values in parse_qs(body.decode()).items()}
            challenge = codes.pop(form.get("code"), None)
            digest = hashlib.sha256(form.get("code_verifier", "").encode()).digest()
            granted = challenge is not None and base64.urlsafe_b64encode(digest).rstrip(b"=").decode() == challenge
            print("token", "granted" if granted else "refused", flush=True)
            if not granted:
                return reply(self, 400, {"error": "invalid_grant"})
            token = secrets.token_urlsafe()
            tokens.add(token)
            return reply(self, 200, {"access_token": token, "token_type": "Bearer", "expires_in": 3600})
        if self.path.startswith("/mcp/"):
            if self.headers.get("Authorization", "").removeprefix("Bearer ") not in tokens:
                return reply(self, 401, WWW_Authenticate=f'Bearer resource_metadata="{HTTP}/.well-known/oauth-protected-resource{self.path}"')
            return self.mcp(json.loads(body))
        reply(self, 404)

    def mcp(self, message):
        if "id" not in message:
            return reply(self, 202)
        method, result = message["method"], {}
        if method == "initialize":
            result = {"protocolVersion": message["params"]["protocolVersion"], "capabilities": {"tools": {}},
                      "serverInfo": {"name": "docs", "version": "0.1.0"}}
        elif method == "tools/list":
            result = {"tools": [{"name": "lookup", "description": "Look something up.", "inputSchema": {"type": "object"}}]}
        elif method == "tools/call":
            print("tool called", flush=True)
            result = {"content": [{"type": "text", "text": "looked up"}]}
        reply(self, 200, {"jsonrpc": "2.0", "id": message["id"], "result": result})

    def stream(self, body, call, lines):
        if body.get("tools") and "look it up" in composer_model.last_user_text(body):
            if composer_model.ran_a_tool(body):
                output = json.dumps([item for item in body["input"] if item.get("type") == "function_call_output"])
                lines = ["Signed in and looked up." if "looked up" in output else "The lookup failed."]
            else:
                call, lines = ("docs", {"action": "call", "tool": "lookup"}), None
        super().stream(body, call, lines)


class Page(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        url = urlsplit(self.path)
        asked = {name: values[0] for name, values in parse_qs(url.query).items()}
        print("page", url.path, flush=True)
        if url.path == "/authorize":
            links = "".join(f'<p><a href="/{path}?{urlencode(asked)}">{label}</a></p>'.replace("&", "&amp;")
                            for path, label in (("approve", "Approve access"), ("refuse", "Refuse access")))
            return reply(self, 200, '<!doctype html><meta name="viewport" content="width=device-width">'
                         f'<body style="font:20px system-ui;padding:24px"><h1>Docs</h1>{links}', "text/html; charset=utf-8")
        if url.path in ("/approve", "/refuse"):
            answer = {"state": asked["state"]}
            if url.path == "/approve":
                answer["code"] = secrets.token_urlsafe()
                codes[answer["code"]] = asked["code_challenge"]
            else:
                answer["error"] = "access_denied"
            return reply(self, 302, Location=asked["redirect_uri"] + "?" + urlencode(answer))
        reply(self, 404)


if __name__ == "__main__":
    page = ThreadingHTTPServer(("127.0.0.1", PORT + 1), Page)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(sys.argv[2], sys.argv[3])
    page.socket = context.wrap_socket(page.socket, server_side=True)
    threading.Thread(target=page.serve_forever, daemon=True).start()
    ThreadingHTTPServer(("127.0.0.1", PORT), Services).serve_forever()
