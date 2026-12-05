#!/usr/bin/env python3
"""Tests for kp-token.sh: which source answers, and that the value only ever reaches stdout.

Stdlib only and runnable on its own (`python3 test_kp_token.py`), like the other skill-script tests:
the claudebox has no pytest. A fake `op` on PATH plays 1Password.
"""

from __future__ import annotations

import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name("kp-token.sh")


class KpToken(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.cfg = self.tmp / "cfg"
        self.cfg.mkdir()
        self.repo = self.tmp / "repo"
        self.repo.mkdir()

    def fake_op(self, value: str | None) -> None:
        op = self.bin / "op"
        body = f"printf '%s' '{value}'" if value else "echo 'account is not signed in' >&2; exit 1"
        op.write_text(f"#!/usr/bin/env bash\n{body}\n")
        op.chmod(0o755)

    def run_script(
        self, *args: str, kp_token: str | None = None
    ) -> subprocess.CompletedProcess[str]:
        env = {
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "HOME": str(self.tmp),
            "KP_CONFIG_DIR": str(self.cfg),
            "KP_REPO": str(self.repo),
        }
        if kp_token is not None:
            env["KP_TOKEN"] = kp_token
        return subprocess.run([str(SCRIPT), *args], env=env, capture_output=True, text=True)

    def assert_token(self, proc: subprocess.CompletedProcess[str], value: str, source: str) -> None:
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout, value)
        self.assertIn(source, proc.stderr)
        self.assertNotIn(value, proc.stderr)

    def test_the_callers_token_wins(self) -> None:
        self.fake_op("op-token-1")
        self.assert_token(
            self.run_script(kp_token="runner-token"), "runner-token", "from the caller"
        )

    def test_1password_comes_before_files(self) -> None:
        self.fake_op("op-token-1")
        (self.cfg / "kp-token").write_text("scoped-token\n")
        self.assert_token(self.run_script(), "op-token-1", "1Password")

    def test_dotenv_when_1password_is_not_signed_in(self) -> None:
        self.fake_op(None)
        (self.repo / ".env").write_text("KP_API_TOKEN=dev-token-22\n")
        self.assert_token(self.run_script(), "dev-token-22", ".env")

    def test_claudebox_scoped_files_by_purpose(self) -> None:
        self.fake_op(None)
        (self.cfg / "kp-token").write_text("weekly-scoped\n")
        (self.cfg / "kp-ingest-token").write_text(" ingest-scoped \n")
        self.assert_token(self.run_script(), "weekly-scoped", "kp-token")
        self.assert_token(self.run_script("--ingest"), "ingest-scoped", "kp-ingest-token")

    def test_nothing_found_explains_every_source(self) -> None:
        proc = self.run_script("--ingest")
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(proc.stdout, "")
        self.assertIn("kp-ingest-token", proc.stderr)
        self.assertIn("infra/claudebox/README.md", proc.stderr)

    def test_unknown_argument(self) -> None:
        self.assertEqual(self.run_script("--season").returncode, 2)


if __name__ == "__main__":
    unittest.main(verbosity=1)
