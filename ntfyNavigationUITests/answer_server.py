# SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
# Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
# usage: answer_server.py <seconds to run>
# Local answer server the notif UI fixtures (inbox_seed.py) expect on 127.0.0.1:8765: /ok answers at once, /slow holds 6 s,
# a topic POST echoes an ntfy message, a poll returns nothing. Loopback only; run beside the simulator.
import http.server, json, time, sys, os, threading
class H(http.server.BaseHTTPRequestHandler):
    def out(self, body=b"", t="application/json"):
        self.send_response(200); self.send_header("Content-Type", t); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        b = self.rfile.read(int(self.headers.get("Content-Length") or 0)); print("POST", self.path, b[:80], flush=True)
        if self.path.startswith("/slow"): time.sleep(6)
        self.out(json.dumps({"id": "hook%d" % time.time_ns(), "time": int(time.time()), "event": "message", "topic": self.path.strip("/") or "x", "message": b.decode("utf8", "replace")}).encode())
    do_PUT = do_POST
    def do_GET(self):
        print("GET", self.path[:80], flush=True)
        # The agent's confirmation of the seeded question q-live (testAgentAckCapture), stamped now:
        # the app ignores one older than its question.
        ack = {"id": "hookack1", "time": int(time.time()), "event": "message", "topic": "home", "sequence_id": "q-live", "tags": ["ack"], "message": "Got: Restart"}
        if self.path.split("?")[0].endswith("/auth"): return self.out(b'{"success":true}')  # the Subscribe check
        self.out((json.dumps(ack) + "\n").encode() if self.path.startswith("/home/json") else b"", "application/x-ndjson")
    def log_message(self, *a): pass
threading.Timer(float(sys.argv[1]), lambda: os._exit(0)).start()
http.server.ThreadingHTTPServer(("127.0.0.1", 8765), H).serve_forever()
