#!/usr/bin/env python3
"""A stand-in for an OpenAI-compatible chat completions endpoint, such as Groq's, for the end-to-end tests.

It streams a canned reply as server-sent events and logs every request body
to a file, one JSON object per line.

A test chooses how the server behaves with a scenario. It POSTs
{"scenario": NAME} to /control, and the scenario holds for every request
after it until the next one. The test runner sets it back to "normal" after
each test. The scenarios:

  normal            a short answer and, when the request has the tool, two
                    proposals; the answer names the turn and the question
  long              an answer of twelve lines
  slow              a first word, then a stall of 30 seconds
  ratelimit         429 with a JSON error
  server_error      500 with a JSON error
  bad_gateway       502 with an HTML body
  not_sse           200 with an HTML page instead of an event stream
  bad_json          an event whose data is not JSON
  stream_error      some text, then an error object in the stream
  drop              some text, then the connection closes mid-stream
  no_done           the normal reply, without the final [DONE]
  empty             a stream with no text and no proposals
  split             the normal reply, sent a few bytes at a time
  hang              the request is read, and nothing is ever sent
  hang_after_head   the response head is sent, and then nothing
  keyless           a local server: a request must come without an API key,
                    and is then answered as in normal
"""

import json
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

GOOD_KEY = "good-key"
LOG_PATH = None
SCENARIOS = {
    "normal", "long", "slow", "ratelimit", "server_error", "bad_gateway", "not_sse",
    "bad_json", "stream_error", "drop", "no_done", "split", "hang", "hang_after_head", "empty",
    "keyless",
}

state_lock = threading.Lock()
scenario = "normal"


def chunk(delta):
    return "data: " + json.dumps({"choices": [{"index": 0, "delta": delta}]}) + "\n\n"


def tool_call(index, command):
    arguments = json.dumps({"command": command})
    half = len(arguments) // 2
    yield chunk({"tool_calls": [{
        "index": index, "id": f"call_{index}", "type": "function",
        "function": {"name": "propose_command", "arguments": arguments[:half]},
    }]})
    yield chunk({"tool_calls": [{"index": index, "function": {"arguments": arguments[half:]}}]})


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send_body(self, status, content_type, body):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def send_json(self, status, payload):
        self.send_body(status, "application/json", json.dumps(payload))

    def do_POST(self):
        global scenario
        length = int(self.headers.get("Content-Length", "0"))
        request = json.loads(self.rfile.read(length))

        if self.path == "/control":
            name = request.get("scenario")
            if name not in SCENARIOS:
                self.send_json(400, {"error": f"unknown scenario {name!r}"})
                return
            with state_lock:
                scenario = name
            self.send_json(200, {"scenario": name})
            return

        with state_lock:
            current = scenario
        with open(LOG_PATH, "a") as log:
            log.write(json.dumps(request) + "\n")

        if current == "keyless":
            if "Authorization" in self.headers:
                self.send_json(401, {"error": {"message": "This server takes no API key"}})
                return
            current = "normal"
        elif self.headers.get("Authorization") != f"Bearer {GOOD_KEY}":
            self.send_json(401, {"error": {
                "message": "Invalid API Key", "type": "invalid_request_error", "code": "invalid_api_key"}})
            return

        if current == "hang":
            time.sleep(120)
            return
        if current == "ratelimit":
            self.send_json(429, {"error": {"message": "Rate limit reached", "code": "rate_limit_exceeded"}})
            return
        if current == "server_error":
            self.send_json(500, {"error": {"message": "upstream exploded", "type": "server_error"}})
            return
        if current == "bad_gateway":
            self.send_body(502, "text/html", "<html><body><h1>502 Bad Gateway</h1></body></html>")
            return
        if current == "not_sse":
            self.send_body(200, "text/html", "<html><body>Welcome to the proxy login page</body></html>\n")
            return

        self.stream(request, current)

    def stream(self, request, current):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.flush()

        def send(text):
            data = text.encode()
            if current == "split":
                # A few bytes per chunk, so that event lines arrive in pieces.
                for i in range(0, len(data), 3):
                    piece = data[i:i + 3]
                    self.wfile.write(f"{len(piece):x}\r\n".encode() + piece + b"\r\n")
                    self.wfile.flush()
                    time.sleep(0.001)
                return
            self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
            self.wfile.flush()

        users = [m for m in request["messages"] if m["role"] == "user"]
        question = users[-1]["content"]
        try:
            if current == "hang_after_head":
                time.sleep(120)
                return
            send(chunk({"role": "assistant", "content": ""}))
            if current == "empty":
                send("data: [DONE]\n\n")
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
                return
            if current == "bad_json":
                send("data: {this is not json\n\n")
                return
            if current == "slow":
                send(chunk({"content": "This will take a while"}))
                time.sleep(30)
            if current == "stream_error":
                send(chunk({"content": "Partial answer "}))
                send("data: " + json.dumps({"error": {"message": "model overloaded", "type": "server_error"}}) + "\n\n")
                return
            if current == "drop":
                send(chunk({"content": "Partial answer "}))
                # Close without the last chunk of the body.
                self.connection.shutdown(socket.SHUT_RDWR)
                return
            if current == "long":
                for n in range(1, 13):
                    send(chunk({"content": f"answer line {n}\n"}))
            else:
                turn = len(users)
                for word in f"Mock answer {turn} to: {question[-40:]}".split(" "):
                    send(chunk({"content": word + " "}))
                    time.sleep(0.01)
            if "tools" in request:
                for part in tool_call(0, f"echo picked-{len(users)} && cd /tmp"):
                    send(part)
                for part in tool_call(1, "ls -la | head -n 3"):
                    send(part)
            send(chunk({}))
            if current != "no_done":
                send("data: [DONE]\n\n")
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass


def main():
    global LOG_PATH
    LOG_PATH = sys.argv[1]
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    print(server.server_address[1], flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
