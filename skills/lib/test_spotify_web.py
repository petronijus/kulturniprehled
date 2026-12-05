#!/usr/bin/env python3
"""Tests for spotify_web: on a credproxy host no credential is read or sent; elsewhere the token is.

Stdlib only and runnable on its own (`python3 test_spotify_web.py`): the claudebox has no pytest.
A local HTTP server plays the proxy (plain-http request forwarding, which is how a proxy sees an
http:// URL) and records what arrives.
"""

from __future__ import annotations

import http.server
import importlib.util
import os
import pathlib
import ssl
import tempfile
import threading
import unittest
from unittest import mock

HERE = pathlib.Path(__file__).parent
spec = importlib.util.spec_from_file_location("spotify_web", HERE / "spotify_web.py")
assert spec and spec.loader
spotify_web = importlib.util.module_from_spec(spec)
spec.loader.exec_module(spotify_web)


class Recorder(http.server.BaseHTTPRequestHandler):
    seen: list[dict[str, str]] = []  # noqa: RUF012

    def do_GET(self) -> None:
        Recorder.seen.append({"path": self.path, **{k.lower(): v for k, v in self.headers.items()}})
        body = b'{"ok": true}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args: object) -> None:
        pass


class SpotifyWeb(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.server = http.server.HTTPServer(("127.0.0.1", 0), Recorder)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        Recorder.seen.clear()

    def tearDown(self) -> None:
        self.server.shutdown()

    def credproxy(self) -> pathlib.Path:
        conf = self.tmp / "credproxy"
        conf.mkdir()
        (conf / "agent-name").write_text("claudebox\n")
        (conf / "agent-password").write_text("agent-pw\n")
        (conf / "address").write_text(f"127.0.0.1:{self.server.server_port}\n")
        paths = ssl.get_default_verify_paths()
        cafile = paths.cafile or paths.openssl_cafile
        (conf / "ca-bundle.pem").write_bytes(pathlib.Path(cafile).read_bytes())
        return conf

    def test_through_credproxy_without_any_credential(self) -> None:
        conf = self.credproxy()
        env = {"CREDPROXY_CONFIG": str(conf), "SP_TOKEN": "must-not-be-sent"}
        with (
            mock.patch.dict(os.environ, env),
            mock.patch.object(
                spotify_web,
                "exchange_refresh_token",
                side_effect=AssertionError("no 1Password here"),
            ),
        ):
            sp = spotify_web.Spotify.from_env()
            self.assertEqual(sp.via, "credproxy")
            with sp.open("http://api.example.test/v1/search?q=x") as resp:
                self.assertEqual(resp.read(), b'{"ok": true}')
        (seen,) = Recorder.seen
        # A proxy is sent the absolute form.
        self.assertEqual(seen["path"], "http://api.example.test/v1/search?q=x")
        self.assertNotIn("authorization", seen)
        self.assertTrue(seen["proxy-authorization"].startswith("Basic "))

    def test_direct_sends_the_callers_token(self) -> None:
        env = {"CREDPROXY": "0", "SP_TOKEN": "access-token-1"}
        with mock.patch.dict(os.environ, env):
            sp = spotify_web.Spotify.from_env()
        self.assertEqual(sp.via, "direct")
        req = sp.request(f"http://127.0.0.1:{self.server.server_port}/v1/me")
        with sp.open(req) as resp:
            resp.read()
        self.assertEqual(Recorder.seen[0]["authorization"], "Bearer access-token-1")

    def test_incomplete_credproxy_config_is_not_used(self) -> None:
        conf = self.credproxy()
        (conf / "ca-bundle.pem").unlink()
        with mock.patch.dict(os.environ, {"CREDPROXY_CONFIG": str(conf)}):
            self.assertIsNone(spotify_web.credproxy_config())

    def test_failed_exchange_never_shows_the_reply(self) -> None:
        op = mock.patch.object(spotify_web, "_op_field", return_value="secret-value-123")
        fail = mock.patch.object(
            spotify_web.urllib.request, "urlopen", side_effect=OSError("echo secret-value-123")
        )
        with op, fail, self.assertRaises(RuntimeError) as err:
            spotify_web.exchange_refresh_token()
        self.assertNotIn("secret-value-123", str(err.exception))


if __name__ == "__main__":
    unittest.main(verbosity=1)
