import contextlib
import http.client
import os
import socket
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).parents[1] / "bin"))
from feed_the_flock import workspace_auth as auth
from feed_the_flock import workspace_server as server_module


class WorkspaceSecurityTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.patch = mock.patch.object(auth, "STATE_DIR", Path(self.directory.name))
        self.patch.start()
        self.server = server_module.BoundedWorkspaceServer(
            ("127.0.0.1", 0), server_module.WorkspaceHandler
        )
        self.server.request_deadline = 0.4
        self.server.io_timeout = 0.2
        self.server.handle_error = lambda *args: None
        self.port_patch = mock.patch.object(
            server_module, "WORKSPACE_PORT", self.server.server_port
        )
        self.port_patch.start()
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        self.port_patch.stop()
        self.patch.stop()
        self.directory.cleanup()

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection(
            "127.0.0.1", self.server.server_port, timeout=2
        )
        connection.request(method, path, body=body, headers=headers or {})
        response = connection.getresponse()
        result = response.status, dict(response.getheaders()), response.read()
        connection.close()
        return result

    def test_unauthenticated_private_reads_mutations_and_streams_are_denied(self):
        for method, path in [
            ("GET", "/api/buckets"),
            ("GET", "/api/events"),
            ("POST", "/api/routing"),
        ]:
            status, _, _ = self.request(
                method,
                path,
                b"{}" if method == "POST" else None,
                {"Content-Type": "application/json"},
            )
            self.assertEqual(status, 403)

    def test_cookie_and_cli_auth_work_but_forged_credentials_fail(self):
        for headers in [
            {"Cookie": auth.COOKIE + "=wrong"},
            {"Authorization": "Bearer wrong"},
        ]:
            self.assertEqual(self.request("GET", "/not-found", headers=headers)[0], 403)
        self.assertEqual(
            self.request(
                "GET",
                "/not-found",
                headers={"Authorization": "Bearer " + self.server.session_token},
            )[0],
            404,
        )
        self.assertEqual(
            self.request(
                "GET",
                "/not-found",
                headers={"Cookie": auth.COOKIE + "=" + self.server.session_token},
            )[0],
            404,
        )

    def test_private_bootstrap_creates_httponly_strict_session_without_url_secret(self):
        self.assertEqual(
            self.request("POST", "/session", "token=wrong", {"Origin": "null"})[0], 403
        )
        status, headers, body = self.request(
            "POST", "/session", "token=" + self.server.session_token, {"Origin": "null"}
        )
        self.assertEqual(status, 200)
        self.assertIn("HttpOnly", headers["Set-Cookie"])
        self.assertIn("SameSite=Strict", headers["Set-Cookie"])
        self.assertNotIn(self.server.session_token.encode(), body)
        self.assertEqual(
            os.stat(Path(self.directory.name) / "workspace-token").st_mode & 0o777,
            0o600,
        )
        self.assertNotIn(self.server.session_token, auth.login_url("inbox"))

    def test_partial_bodies_and_slow_headers_release_all_worker_slots(self):
        clients = []
        try:
            for index in range(16):
                client = socket.create_connection(self.server.server_address, timeout=1)
                client.sendall(
                    (
                        "POST /api/routing HTTP/1.1\r\nHost: 127.0.0.1:"
                        + str(self.server.server_port)
                        + "\r\nAuthorization: Bearer "
                        + self.server.session_token
                        + "\r\nContent-Type: application/json\r\nContent-Length: 10000\r\n\r\n{"
                    ).encode()
                )
                clients.append(client)
            # Keep sending faster than the inactivity timeout: the absolute
            # deadline must still close the connection and release its slot.
            for _ in range(7):
                time.sleep(0.08)
                for client in clients:
                    with contextlib.suppress(OSError):
                        client.sendall(b" ")
            self.assertEqual(
                self.request(
                    "GET",
                    "/not-found",
                    headers={"Authorization": "Bearer " + self.server.session_token},
                )[0],
                404,
            )
        finally:
            for client in clients:
                client.close()

    def test_slow_header_drip_expires_despite_continuous_activity(self):
        client = socket.create_connection(self.server.server_address, timeout=1)
        try:
            client.sendall(b"GET /not-found HTTP/1.1\r\nX-Slow: ")
            started = time.monotonic()
            for _ in range(8):
                time.sleep(0.08)
                try:
                    client.sendall(b"x")
                except OSError:
                    break
            client.settimeout(1)
            self.assertEqual(client.recv(1024), b"")
            self.assertLess(time.monotonic() - started, 1.5)
        finally:
            client.close()


if __name__ == "__main__":
    unittest.main()
