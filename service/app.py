"""Tiny HTTP service for the Enterprise Bot DevOps take-home.

Endpoints:
  GET /         -> {"app": APP_NAME, "version": VERSION, "pod": <hostname>}
  GET /healthz  -> 200 {"status": "ok"}

Standard library only: two endpoints don't need a framework, and zero
third-party packages means nothing extra to patch or scan.

Where APP_NAME / VERSION come from, checked on every request:
  1. a file named APP_NAME / VERSION in $CONFIG_DIR, if CONFIG_DIR is set and
     the file exists. In Kubernetes the ConfigMap is mounted there, and the
     kubelet updates those files when the ConfigMap changes (within about a
     minute), so GET / follows a ConfigMap patch without a pod restart.
  2. otherwise the APP_NAME / VERSION environment variable (plain
     `docker run -e ...`, or the env vars the chart also sets from the
     ConfigMap). Env vars are fixed when the process starts.
"""

import json
import os
import signal
import socket
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PORT", "8080"))


def setting(name):
    """Return a setting from the mounted ConfigMap file, else from env."""
    config_dir = os.environ.get("CONFIG_DIR")
    if config_dir:
        try:
            with open(os.path.join(config_dir, name)) as f:
                return f.read().strip()
        except OSError:
            pass  # file missing: fall back to the env var
    return os.environ.get(name, "unknown")


class Handler(BaseHTTPRequestHandler):
    server_version = "demo-service"
    sys_version = ""

    def _send_json(self, status, body):
        payload = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/":
            # Looked up on every request (see setting()), never cached.
            self._send_json(200, {
                "app": setting("APP_NAME"),
                "version": setting("VERSION"),
                "pod": socket.gethostname(),
            })
        elif path == "/healthz":
            self._send_json(200, {"status": "ok"})
        else:
            self._send_json(404, {"error": "not found"})

    def log_message(self, fmt, *args):
        # One line per request to stdout so `kubectl logs` shows it.
        sys.stdout.write("%s - %s\n" % (self.address_string(), fmt % args))
        sys.stdout.flush()


def main():
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)

    # Kubernetes sends SIGTERM before killing the pod: stop accepting new
    # requests and exit cleanly instead of being killed mid-request.
    def stop(signum, _frame):
        print("received signal %d, shutting down" % signum, flush=True)
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    print("listening on :%d" % PORT, flush=True)
    server.serve_forever()
    server.server_close()


if __name__ == "__main__":
    main()
