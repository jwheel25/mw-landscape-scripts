#!/usr/bin/env python3
"""Local reverse proxy that works around a bug in
jansdhillon/terraform-provider-landscape: its generated client
(landscape-go-api-client's client.gen.go) sends Landscape's legacy "action
API" calls (CreateScript, CreateScriptAttachment, etc.) as an HTTP GET to
"/api/?action=<Name>&version=2011-08-01&..." with every parameter —
including base64-encoded script/attachment content — crammed into the
query string via url.Values.Encode(), no matter how large. Past a few KB
that trips the Landscape server's own URI length limit ("414
Request-URI Too Large"). The reference Python client (landscape-api-py3)
sends the exact same logical parameters as a POST body instead, which has
no such limit — confirmed by reading both clients' source.

Earlier versions of this shim also required a "signature=" query
parameter before converting, on the assumption the legacy API used
HMAC query signing like the Python client's docstrings describe. It
doesn't, here: this provider authenticates with a JWT Bearer header
(see client/client.go's authEditor), the same for every call, legacy or
v2. That condition never matched anything, so the conversion below never
actually ran for any request — script creates only ever "worked" by
being small enough to fit under Landscape's raw URI limit as plain,
unconverted GETs; attachments are not, and got a genuine unconverted 414
from the real server. "action=" alone, which only ever appears on these
legacy calls (the v2 REST API's clean paths never have it), is both
necessary and sufficient to detect them.

This proxy sits between Terraform and the real Landscape server
(LANDSCAPE_UPSTREAM_BASE_URL). Any GET request whose query string carries
the legacy action API's unmistakable marker (action=...) is reissued as a
POST to the same path with that same query string moved into the request
body — producing a request indistinguishable from what the reference
Python client sends. Every other request (the v2 REST API's normal GETs
for list/read, which are not oversized and never have "action=") is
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
import threading
import traceback
import urllib.error
import urllib.request


def _log(msg: str) -> None:
    sys.stderr.write(msg if msg.endswith("\n") else msg + "\n")
    sys.stderr.flush()


# Any exception a request-handling thread doesn't catch itself would
# otherwise only go to the *original* sys.stderr captured when the
# threading module loaded — not necessarily flushed/visible in the
# redirected log file CI reads back after killing this process. Route it
# through the same explicit, flushed logger as everything else.
def _log_thread_exception(args):
    _log(
        "shim: UNCAUGHT exception in "
        f"{args.thread.name}: {''.join(traceback.format_exception(args.exc_type, args.exc_value, args.exc_traceback))}"
    )


threading.excepthook = _log_thread_exception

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
# Headroom above LANDSCAPE_ATTACHMENT_CHUNK_BYTES's default (5,000,000,
# see tools/terraform_manifest.py) plus URL-encoding inflation (base64's
# "+"/"/"/"=" become 3 bytes each) and the other query params.
MAX_LINE = 8 * 1024 * 1024


class Handler(http.server.BaseHTTPRequestHandler):
    # Based on http.server.BaseHTTPRequestHandler.handle_one_request()
    # (CPython 3.12): the two line-length literals (65537/65536) are
    # raised to MAX_LINE, and a catch-all logging except clause is added
    # below — parse_request() itself (including its Expect: 100-continue
    # handling) is untouched, inherited as-is.
    def handle_one_request(self):
        try:
            self.raw_requestline = self.rfile.readline(MAX_LINE + 1)
            if len(self.raw_requestline) > MAX_LINE:
                self.requestline = ""
                self.request_version = ""
                self.command = ""
                _log(f"shim: request line exceeded MAX_LINE ({len(self.raw_requestline)} bytes read)")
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
        except Exception:
            # Anything else (a bug in _proxy, a broken-pipe write, etc.)
            # would otherwise propagate up to socketserver and only
            # surface via the thread excepthook above — log it here too,
            # with the request line that triggered it, before re-raising.
            _log(f"shim: exception handling {self.raw_requestline!r}: {traceback.format_exc()}")
            raise

    def do_GET(self):
        self._proxy("GET")

    def do_POST(self):
        self._proxy("POST")

    def _proxy(self, method):
        # Logged before anything else that could fail (query-length check,
        # conversion, the upstream call itself) — so a request that reaches
        # this method always leaves at least this one line in the log,
        # even if something downstream throws.
        _log(
            f"shim: incoming {self.command} path={self.path.partition('?')[0]!r} "
            f"raw_request_line_len={len(self.raw_requestline)} "
            f"content_length_header={self.headers.get('Content-Length')!r}"
        )

        path, _, query = self.path.partition("?")
        body = b""
        converted = False
        if method == "GET" and "action=" in query:
            # Legacy action API call — reissue as POST with the query
            # string moved into the body, exactly like the reference
            # Python client does.
            method = "POST"
            body = query.encode("utf-8")
            query = ""
            converted = True
        elif method == "POST":
            length = int(self.headers.get("Content-Length", 0))
            body = self.rfile.read(length) if length else b""

        _log(
            f"shim: routing path={path!r} query_len={len(query)} body_len={len(body)} "
            f"converted_to_post={converted}"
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
                resp_body = resp.read()
                _log(f"shim: upstream responded {resp.status} ({len(resp_body)} bytes)")
                self._relay(resp.status, resp.getheaders(), resp_body)
        except urllib.error.HTTPError as e:
            resp_body = e.read()
            _log(f"shim: upstream responded {e.code} ({len(resp_body)} bytes): {resp_body[:500]!r}")
            self._relay(e.code, e.headers.items() if e.headers else [], resp_body)
        except Exception as e:
            _log(f"shim: upstream request failed: {e!r}")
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
        _log("shim: " + (fmt % args))


def main() -> int:
    with socketserver.ThreadingTCPServer(("127.0.0.1", PORT), Handler) as httpd:
        print(f"legacy_action_shim listening on 127.0.0.1:{PORT} -> {UPSTREAM}", flush=True)
        httpd.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
