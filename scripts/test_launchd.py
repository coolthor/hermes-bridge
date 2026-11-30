"""Exercise the real launch entry with a fake dashboard and bridge process."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class LaunchdTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / "scripts").mkdir()
        shutil.copy(Path(__file__).with_name("run-bridge.sh"), self.root / "scripts")
        (self.root / "target/release").mkdir(parents=True)
        self.bin = self.root / "target/release/hermes-bridge"
        self.bin.write_text('#!/bin/bash\n'
                            'test -z "${HERMES_SESSION_TOKEN+x}" || exit 41\n'
                            'test -z "${HERMES_DASHBOARD_SESSION_TOKEN+x}" || exit 42\n'
                            'test "$HERMES_BRIDGE_LOG" = launchd || exit 43\n'
                            'echo "foreground:$HERMES_DASHBOARD"\nexit 23\n')
        self.bin.chmod(0o755)
        self.mocks = self.root / "mocks"
        self.mocks.mkdir()
        for name, body in {"curl": 'exit "${MOCK_CURL_STATUS:-0}"', "sleep": "exit 0"}.items():
            p = self.mocks / name
            p.write_text("#!/bin/bash\n" + body + "\n")
            p.chmod(0o755)
        self.env = {**os.environ, "HOME": str(self.root),
                    "PATH": str(self.mocks) + ":/usr/bin:/bin",
                    "HERMES_SESSION_TOKEN": "test-stale-value",
                    "HERMES_DASHBOARD_SESSION_TOKEN": "test-stale-value"}

    def run_entry(self, target="127.0.0.1:9119"):
        return subprocess.run(["/bin/bash", str(self.root / "scripts/run-bridge.sh"),
                               "--launchd", target], env=self.env,
                              capture_output=True, text=True, timeout=10)

    def test_foreground_preserves_child_exit_and_removes_stale_credentials(self):
        log = self.root / ".hermes-bridge/bridge.log"
        log.parent.mkdir()
        log.write_text("existing log\n")
        result = self.run_entry()
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertEqual(result.stdout.strip(), "foreground:127.0.0.1:9119")
        self.assertEqual(log.read_text(), "existing log\n")

    def test_legacy_cannot_terminate_a_foreground_bridge(self):
        bridge_state = self.root / ".hermes-bridge"
        bridge_state.mkdir()
        (bridge_state / "bridge.lock").write_text("2468\n")
        for name, body in {
            "pgrep": "echo 1234",
            "lsof": "echo 127.0.0.1:9123",
            "curl": """case "$*" in
  */api/status) echo '{"version":"test"}' ;;
  *) echo 'window.__HERMES_SESSION_TOKEN__="fixture"' ;;
esac""",
            "ps": "echo /test/foreground/hermes-bridge",
            "pkill": 'touch "$HOME/global-kill-called"',
        }.items():
            fake = self.mocks / name
            fake.write_text("#!/bin/bash\n" + body + "\n")
            fake.chmod(0o755)

        result = subprocess.run(["/bin/bash", str(self.root / "scripts/run-bridge.sh")],
                                env=self.env, capture_output=True, text=True, timeout=10)
        self.assertFalse((self.root / "global-kill-called").exists())
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("already running outside this launcher", result.stderr)

    def test_non_loopback_refused(self):
        result = self.run_entry("0.0.0.0:9119")
        self.assertEqual(result.returncode, 1)
        self.assertIn("requires a loopback", result.stderr)

    def test_missing_binary_does_not_build_in_service(self):
        self.bin.unlink()
        result = self.run_entry()
        self.assertEqual(result.returncode, 1)
        self.assertIn("Build the release binary", result.stderr)

    def test_dashboard_unavailable_exits_for_launchd_retry(self):
        self.env["MOCK_CURL_STATUS"] = "7"
        result = self.run_entry()
        self.assertEqual(result.returncode, 1)
        self.assertIn("launchd will retry", result.stderr)


if __name__ == "__main__":
    unittest.main()
