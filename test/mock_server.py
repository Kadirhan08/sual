#!/usr/bin/env python3
"""A stand-in for Groq's chat completions endpoint, for the end-to-end tests.

It streams a canned reply as server-sent events and logs every request body
to a file, one JSON object per line.

Words in the last user message change the reply:
  slow       the reply stalls, so the test can stop it
  ratelimit  the server answers 429
  long       the answer has twelve lines
"""

import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

GOOD_KEY = "good-key"
LOG_PATH = None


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

    def send_json(self, status, payload):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        request = json.loads(self.rfile.read(length))
        with open(LOG_PATH, "a") as log:
            log.write(json.dumps(request) + "\n")

        if self.headers.get("Authorization") != f"Bearer {GOOD_KEY}":
            self.send_json(401, {"error": {
                "message": "Invalid API Key", "type": "invalid_request_error", "code": "invalid_api_key"}})
            return

        users = [m for m in request["messages"] if m["role"] == "user"]
        question = users[-1]["content"]
        if "ratelimit" in question:
            self.send_json(429, {"error": {"message": "Rate limit reached", "code": "rate_limit_exceeded"}})
            return

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        self.end_headers()

        def send(text):
            data = text.encode()
            self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
            self.wfile.flush()

        try:
            send(chunk({"role": "assistant", "content": ""}))
            if "slow" in question:
                send(chunk({"content": "This will take a while"}))
                time.sleep(30)
            if "long" in question:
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
            send("data: [DONE]\n\n")
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass


def main():
    global LOG_PATH
    LOG_PATH = sys.argv[1]
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
