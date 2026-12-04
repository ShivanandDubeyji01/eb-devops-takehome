"""Unit tests, run in the Docker build's test stage."""

import json
import os
import socket
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

from app import Handler


class AppTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        cls.base = "http://127.0.0.1:%d" % cls.server.server_address[1]
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def get(self, path):
        with urllib.request.urlopen(self.base + path) as resp:
            return resp.status, json.loads(resp.read())

    def test_root_reads_env_at_request_time(self):
        os.environ["APP_NAME"] = "first"
        os.environ["VERSION"] = "1.0.0"
        self.assertEqual(self.get("/")[1]["app"], "first")
        os.environ["APP_NAME"] = "second"
        os.environ["VERSION"] = "2.0.0"
        status, body = self.get("/")
        self.assertEqual(status, 200)
        self.assertEqual(body, {"app": "second", "version": "2.0.0",
                                "pod": socket.gethostname()})

    def test_config_dir_file_wins_and_is_reread(self):
        # Simulates a mounted ConfigMap: the kubelet rewrites the files when
        # the ConfigMap changes, and GET / must follow without a restart.
        os.environ["APP_NAME"] = "from-env"
        os.environ["VERSION"] = "1.0.0"
        with tempfile.TemporaryDirectory() as d:
            os.environ["CONFIG_DIR"] = d
            try:
                # Only VERSION is mounted: APP_NAME must fall back to env.
                with open(os.path.join(d, "VERSION"), "w") as f:
                    f.write("2.0.0")
                body = self.get("/")[1]
                self.assertEqual(body["app"], "from-env")
                self.assertEqual(body["version"], "2.0.0")

                with open(os.path.join(d, "APP_NAME"), "w") as f:
                    f.write("patched\n")
                self.assertEqual(self.get("/")[1]["app"], "patched")
            finally:
                del os.environ["CONFIG_DIR"]

    def test_healthz(self):
        self.assertEqual(self.get("/healthz")[0], 200)

    def test_unknown_path_is_404(self):
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            self.get("/nope")
        self.assertEqual(ctx.exception.code, 404)


if __name__ == "__main__":
    unittest.main()
