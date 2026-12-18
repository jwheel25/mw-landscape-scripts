#!/usr/bin/env python3
"""Local reverse proxy that works around a bug in
jansdhillon/terraform-provider-landscape: its generated client sends
Landscape's legacy HMAC "action API" calls (CreateScript,
CreateScriptAttachment, etc.) as an HTTP GET with every parameter —
including base64-encoded script/attachment content — crammed into the
query string. Past a few KB that trips the Landscape server's own URI
length limit ("414 Request-URI Too Large"). The reference Python client
(landscape-api-py3) computes the exact same HMAC signature but sends the
params as a POST body instead, which has no such limit — confirmed by
reading both clients' source.

This proxy sits between Terraform and the real Landscape server
(LANDSCAPE_UPSTREAM_BASE_URL). Any GET request whose query string carries
the legacy action API's unmistakable markers (action=...&signature=...) is
reissued as a POST to the same path with that same query string moved into
the request body — producing a request indistinguishable from what the
reference Python client sends, since the HMAC signature is computed over
the logical parameters, not the transport method. Every other request
(the v2 REST API's normal GETs for list/read, which are not oversized) is
forwarded unchanged.

Usage:
  LANDSCAPE_UPSTREAM_BASE_URL=https://landscape.example.org SHIM_PORT=8765 \
      python3 tools/legacy_action_shim.py

Point LANDSCAPE_BASE_URL at http://127.0.0.1:$SHIM_PORT for the
"terraform apply" step only — tools/adopt_existing_scripts.py talks to
Landscape's v2 REST API directly and never hits this bug, so it keeps
using the real LANDSCAPE_BASE_URL.
"""
import http.server
import os
import socketserver
import sys
import urllib.error
import urllib.request

UPSTREAM = os.environ["LANDSCAPE_UPSTREAM_BASE_URL"].rstrip("/")
PORT = int(os.environ.get("SHIM_PORT", "8765"))

# Stripped on both the outgoing request to upstream and the relayed
# response — framing/connection headers that don't make sense to forward
# verbatim through a proxy that may change the method or body.
HOP_BY_HOP = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailers", "transfer-encoding", "upgrade", "host", "content-length",
}


# http.server.BaseHTTPRequestHandler.handle_one_request() hardcodes a
# 64 KB cap on the request line itself (readline(65537), reject if over
# 65536) — rejecting the oversized GET this shim exists to fix before our
# own code ever runs, via Python's own default 414 error page (distinct
# from the "414 Request-URI Too Large" nginx page Landscape itself would
# send). Overridden below with a much higher cap, since the Terraform
# provider sends these oversized GETs straight at this shim's own socket.
MAX_LINE = 4 * 1024 * 1024


class Handler(http.server.BaseHTTPRequestHandler):
    # Faithful copy of http.server.BaseHTTPRequestHandler.handle_one_request
    # (CPython 3.12) with only the two line-length literals (65537/65536)
    # raised to MAX_LINE — parse_request() itself (including its Expect:
    # 100-continue handling) is untouched, inherited as-is.
    def handle_one_request(self):
        try:
            self.raw_requestline = self.rfile.readline(MAX_LINE + 1)
            if len(self.raw_requestline) > MAX_LINE:
                self.requestline = ""
                self.request_version = ""
                self.command = ""
                self.send_error(http.HTTPStatus.REQUEST_URI_TOO_LONG)
                return
            if not self.raw_requestline:
                self.close_connection = True
                return
            if not self.parse_request():
                return
            mname = "do_" + self.command
            if not hasattr(self, mname):
                self.send_error(http.HTTPStatus.NOT_IMPLEMENTED, f"Unsupported method ({self.command!r})")
                return
            getattr(self, mname)()
            self.wfile.flush()
        except TimeoutError as e:
            self.log_error("Request timed out: %r", e)
            self.close_connection = True

    def do_GET(self):
        self._proxy("GET")

    def do_POST(self):
        self._proxy("POST")

    def _proxy(self, method):
        path, _, query = self.path.partition("?")
        body = b""
        converted = False
        if method == "GET" and "signature=" in query and "action=" in query:
            # Legacy HMAC action API call — reissue as POST with the query
            # string moved into the body, exactly like the reference
            # Python client does.
            method = "POST"
            body = query.encode("utf-8")
            query = ""
            converted = True
        elif method == "POST":
            length = int(self.headers.get("Content-Length", 0))
            body = self.rfile.read(length) if length else b""

        sys.stderr.write(
            f"shim: incoming {self.command} path={path!r} query_len={len(query)} "
            f"converted_to_post={converted}\n"
        )

        url = UPSTREAM + path + (("?" + query) if query else "")
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP}
        if converted:
            # Only for a GET-to-POST conversion — a real POST (e.g. the
            # provider's JSON login call) already has its own correct
            # Content-Type, which must pass through untouched.
            headers["Content-Type"] = "application/x-www-form-urlencoded"

        req = urllib.request.Request(url, data=body or None, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=120) as resp:
                self._relay(resp.status, resp.getheaders(), resp.read())
        except urllib.error.HTTPError as e:
            self._relay(e.code, e.headers.items() if e.headers else [], e.read())
        except Exception as e:
            sys.stderr.write(f"shim: upstream request failed: {e!r}\n")
            self._relay(502, [], f"shim upstream error: {e!r}".encode())

    def _relay(self, status, headers, body):
        self.send_response(status)
        for k, v in headers:
            if k.lower() not in HOP_BY_HOP:
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        sys.stderr.write("shim: " + (fmt % args) + "\n")


def main() -> int:
    with socketserver.ThreadingTCPServer(("127.0.0.1", PORT), Handler) as httpd:
        print(f"legacy_action_shim listening on 127.0.0.1:{PORT} -> {UPSTREAM}", flush=True)
        httpd.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
