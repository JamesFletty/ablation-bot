#!/usr/bin/env python3
"""Tiny reverse proxy for Render.

Hermes' Telegram webhook server (python-telegram-bot) listens only on the
webhook path and does not expose a health route. This process binds $PORT,
answers GET /health with 200, and forwards /telegram to Hermes on the
internal port.

Stdlib only so it can be smoke-tested without installing Hermes.
"""

from __future__ import annotations

import argparse
import http.client
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

UPSTREAM_HOST = "127.0.0.1"
UPSTREAM_PORT = 8081
START_TIME = time.time()
HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
}


def _upstream_ok(timeout: float = 0.4) -> bool:
    try:
        conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=timeout)
        # Hermes may 404 this path; any TCP/HTTP response means the webhook server is up.
        conn.request("GET", "/")
        conn.getresponse()
        conn.close()
        return True
    except OSError:
        return False


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:  # quieter than default
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

    def do_GET(self) -> None:
        path = self.path.split("?", 1)[0]
        if path in {"/health", "/healthz", "/"}:
            self._health()
            return
        if path == "/telegram" or path.startswith("/telegram/"):
            self._proxy()
            return
        self._send(404, b"not found\n", "text/plain; charset=utf-8")

    def do_HEAD(self) -> None:
        path = self.path.split("?", 1)[0]
        if path in {"/health", "/healthz", "/"}:
            self._health(body=False)
            return
        if path == "/telegram" or path.startswith("/telegram/"):
            self._proxy()
            return
        self._send(404, b"", "text/plain; charset=utf-8")

    def do_POST(self) -> None:
        path = self.path.split("?", 1)[0]
        if path == "/telegram" or path.startswith("/telegram/"):
            self._proxy()
            return
        self._send(404, b"not found\n", "text/plain; charset=utf-8")

    def do_PUT(self) -> None:
        self.do_POST()

    def do_PATCH(self) -> None:
        self.do_POST()

    def do_DELETE(self) -> None:
        self.do_POST()

    def _health(self, body: bool = True) -> None:
        payload = {
            "status": "ok",
            "upstream": "up" if _upstream_ok() else "starting",
            "uptime_s": int(time.time() - START_TIME),
        }
        data = (json.dumps(payload) + "\n").encode("utf-8")
        headers = {"Cache-Control": "no-store"}
        if body:
            self._send(200, data, "application/json", headers)
        else:
            self._send(200, b"", "application/json", {**headers, "Content-Length": str(len(data))})

    def _send(self, code: int, data: bytes, content_type: str, extra: dict | None = None) -> None:
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        if extra:
            for k, v in extra.items():
                if k.lower() == "content-length":
                    continue
                self.send_header(k, v)
        self.end_headers()
        if data and self.command != "HEAD":
            self.wfile.write(data)

    def _proxy(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP}
        try:
            conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=60)
            conn.request(self.command, self.path, body=body, headers=headers)
            resp = conn.getresponse()
            resp_body = resp.read()
            self.send_response(resp.status)
            for k, v in resp.getheaders():
                if k.lower() not in HOP_BY_HOP and k.lower() != "content-length":
                    self.send_header(k, v)
            self.send_header("Content-Length", str(len(resp_body)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(resp_body)
            conn.close()
        except OSError:
            self._send(502, b'{"status":"upstream_unavailable"}\n', "application/json")


def main() -> int:
    global UPSTREAM_HOST, UPSTREAM_PORT
    parser = argparse.ArgumentParser(description="Health + Telegram webhook proxy")
    parser.add_argument("--listen", default="0.0.0.0")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--upstream", required=True, help="e.g. http://127.0.0.1:8081")
    args = parser.parse_args()
    parsed = urlparse(args.upstream)
    UPSTREAM_HOST = parsed.hostname or "127.0.0.1"
    UPSTREAM_PORT = parsed.port or 80
    server = ThreadingHTTPServer((args.listen, args.port), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    print(
        f"[health-proxy] listening on {args.listen}:{args.port} "
        f"(GET /health -> 200, /telegram -> {args.upstream})",
        flush=True,
    )
    try:
        thread.join()
    except KeyboardInterrupt:
        server.shutdown()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
