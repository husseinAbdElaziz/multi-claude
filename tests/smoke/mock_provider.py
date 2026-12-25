#!/usr/bin/env python3
"""A fake model provider for the smoke test.

It speaks both APIs that mcc supports and writes every request it gets
to a log file, one JSON object per line. The test reads that log to see
what mcc really sent.

    /v1/...        an OpenAI-compatible provider
    /anth/v1/...   an Anthropic-compatible provider
    /redir/...     answers with a redirect to /v1/... on the same host
    /away/...      answers with a redirect to /v1/... on another host
    /loop/...      answers with a redirect to itself, for ever
    /flaky/...     breaks the connection of its first request. After that it is /v1/...

The model name in a request can ask for a fault. See `openai_chat`.

Start it with the log path. It prints its port on the first line.
It also listens on a second port, under the name "localhost". That is the "other host".
"""
import json
import socket
import struct
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = sys.argv[1]

# Time between two pieces of a streamed answer.
# The test checks that the pieces reach the client one by one.
PAUSE = 0.3

# The port of the "other host". Set at the bottom.
OTHER_PORT = 0

ANSWER = {
    "id": "chatcmpl-mock",
    "choices": [{"index": 0, "finish_reason": "stop", "message": {"role": "assistant", "content": "Hello from the mock"}}],
    "usage": {"prompt_tokens": 11, "completion_tokens": 4},
}


class Provider(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    # True until /flaky/... broke one connection.
    flaky_is_due = True

    def log_message(self, *args):
        pass  # keep the test output clean

    def record(self, body):
        entry = {
            "method": self.command,
            "path": self.path,
            "port": self.server.server_address[1],
            "headers": {name.lower(): value for name, value in self.headers.items()},
            "body": body,
        }
        with open(LOG, "a") as log:
            log.write(json.dumps(entry) + "\n")

    def send_json(self, status, payload, headers=None):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def redirect(self, location):
        self.send_response(307)
        self.send_header("location", location)
        self.send_header("content-length", "0")
        self.end_headers()

    # A streamed answer goes out in HTTP chunks, each one flushed at once.
    def start_stream(self):
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("transfer-encoding", "chunked")
        self.end_headers()

    def send_chunk(self, text):
        data = text.encode()
        self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
        self.wfile.flush()

    def end_stream(self):
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()

    def do_GET(self):
        self.record(None)
        if self.path == "/v1/models":
            return self.send_json(200, {"object": "list", "data": [{"id": "qwen"}, {"id": "llama"}]})
        if self.path == "/anth/v1/models":
            return self.send_json(200, {"data": [{"type": "model", "id": "glm"}, {"type": "model", "id": "glm-air"}, {"type": "model", "id": "claude-via-gateway"}]})
        self.send_json(404, {"error": {"message": "no such route"}})

    def do_POST(self):
        if self.path == "/flaky/chat/completions" and Provider.flaky_is_due:
            Provider.flaky_is_due = False
            self.record("<not read>")
            # Do not read the body. Reset the connection while the client still sends it.
            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            self.close_connection = True
            return

        raw = self.rfile.read(int(self.headers.get("content-length", "0"))).decode()
        try:
            body = json.loads(raw)
        except ValueError:
            body = raw
        self.record(body)

        # The real API takes a query string too, like "?beta=true".
        route = self.path.split("?")[0]
        if route == "/redir/chat/completions":
            self.redirect("/v1/chat/completions")
        elif route == "/away/chat/completions":
            self.redirect("http://localhost:%d/v1/chat/completions" % OTHER_PORT)
        elif route == "/loop/chat/completions":
            self.redirect("/loop/chat/completions")
        elif route in ("/v1/chat/completions", "/flaky/chat/completions"):
            self.openai_chat(body)
        elif route == "/anth/v1/messages/count_tokens":
            self.send_json(200, {"input_tokens": 42})
        elif route == "/anth/v1/messages":
            self.anthropic_messages(body)
        else:
            self.send_json(404, {"error": "no such route"})

    def openai_chat(self, body):
        model = body.get("model")
        if model == "broken":
            return self.send_json(404, {"error": {"message": "model 'broken' not found", "type": "invalid_request_error"}})
        if model == "ratelimit":
            return self.send_json(429, {"error": {"message": "slow down"}}, {"retry-after": "7", "x-should-retry": "true"})
        if model == "error200":
            # Some servers report an error with status 200.
            return self.send_json(200, {"error": {"message": "quota exceeded"}})
        if model == "nostream":
            # A server that cannot stream: plain JSON, though a stream was asked for.
            return self.send_json(200, {"error": {"message": "streaming is not supported"}})
        if model == "badhead":
            # A head with no empty line at its end. That is not valid HTTP.
            self.wfile.write(b"HTTP/1.1 200 O\r\nA\r\n" + b"x" * 64)
            self.close_connection = True
            return
        if model == "short":
            # Promise 500 bytes, send a few, and close.
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", "500")
            self.end_headers()
            self.wfile.write(b'{"choices":[{"mess')
            self.close_connection = True
            return

        if not body.get("stream"):
            return self.send_json(200, ANSWER)

        # Some text, then one tool call in two pieces, then the token counts.
        def event(payload):
            self.send_chunk("data: " + json.dumps(payload) + "\n\n")

        def delta(fields):
            event({"choices": [{"index": 0, "delta": fields}]})

        self.start_stream()
        delta({"role": "assistant", "content": ""})
        if model == "cutoff":
            # The stream ends in the middle: no finish reason and no [DONE].
            delta({"content": "half an"})
            return self.end_stream()
        if model == "dropped":
            # The connection dies in the middle of the stream.
            delta({"content": "half an"})
            self.close_connection = True
            return
        for word in ["Hello", " from", " the", " mock"]:
            delta({"content": word})
            time.sleep(PAUSE)
        delta({"tool_calls": [{"index": 0, "id": "call_1", "type": "function", "function": {"name": "ls", "arguments": "{\"path\":"}}]})
        delta({"tool_calls": [{"index": 0, "function": {"arguments": "\"/tmp\"}"}}]})
        event({"choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]})
        event({"choices": [], "usage": {"prompt_tokens": 11, "completion_tokens": 7}})
        self.send_chunk("data: [DONE]\n\n")
        self.end_stream()

    def anthropic_messages(self, body):
        if body.get("model") == "short":
            # Promise 500 bytes, send a few, and close.
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", "500")
            self.end_headers()
            self.wfile.write(b'{"type":"message","content":[{"type":"text","text":"half an')
            self.close_connection = True
            return

        if body.get("stream"):
            self.start_stream()
            for i in range(4):
                payload = {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "w%d" % i}}
                self.send_chunk("event: content_block_delta\ndata: " + json.dumps(payload) + "\n\n")
                time.sleep(PAUSE)
            self.send_chunk("event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
            return self.end_stream()

        # The real API sends many headers. The proxy must pass all of them on.
        headers = {"request-id": "req_mock"}
        for i in range(40):
            headers["anthropic-ratelimit-test-%d" % i] = str(i)
        self.send_json(200, {
            "id": "msg_mock",
            "type": "message",
            "role": "assistant",
            "model": body.get("model"),
            "content": [{"type": "text", "text": "anthropic-compat ok"}],
            "stop_reason": "end_turn",
            "stop_sequence": None,
            "usage": {"input_tokens": 1, "output_tokens": 2},
        }, headers)


class ProviderOnIPv6(ThreadingHTTPServer):
    address_family = socket.AF_INET6


def serve_in_background(server):
    threading.Thread(target=server.serve_forever, daemon=True).start()


server = ThreadingHTTPServer(("127.0.0.1", 0), Provider)

# The "other host": the name "localhost" with another port.
# That name can mean 127.0.0.1 or ::1, so listen on both when the machine has both.
other = ThreadingHTTPServer(("127.0.0.1", 0), Provider)
OTHER_PORT = other.server_address[1]
serve_in_background(other)
try:
    serve_in_background(ProviderOnIPv6(("::1", OTHER_PORT), Provider))
except OSError:
    pass  # no IPv6 here, or the port is taken there

print(server.server_address[1], flush=True)
server.serve_forever()
