import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest


SCRIPT = Path(__file__).resolve().parent / "live" / "compat_live.sh"


class CompatInterfaceTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.env = os.environ.copy()
        self.env["HOME"] = self.temp.name
        self.env["TMPDIR"] = self.temp.name
        self.env.pop("HYPRLAND_INSTANCE_SIGNATURE", None)
        self.env.pop("XDG_RUNTIME_DIR", None)

    def shell(self, command, *args):
        return subprocess.run(
            ["bash", "-c", 'source "$1"; shift; ' + command, "test", str(SCRIPT), *args],
            env=self.env, text=True, capture_output=True, check=False,
        )

    def test_arguments_and_validation(self):
        path = Path(self.temp.name) / "package"
        (path / "bin").mkdir(parents=True)
        for name in ("crew", "crew-nodes"):
            binary = path / "bin" / name
            binary.write_text("#!/bin/sh\nexit 0\n")
            binary.chmod(0o755)
        result = self.shell(
            'compat_parse "$@" && compat_validate && '
            'printf "%s %s %s %s" "$CLIS" "$STEP_TIMEOUT" "$MODEL_PI" "$TEST_CWD"',
            str(path), "--cli", "pi,claude", "--timeout", "12",
            "--model-pi", "example/model",
        )
        self.assertEqual(result.returncode, 0)
        self.assertEqual(
            result.stdout, f"pi,claude 12 example/model {os.getcwd()}"
        )
        result = self.shell(
            'compat_parse "$@" && compat_validate && printf "%s" "$TEST_CWD"',
            str(path), "--cwd", self.temp.name,
        )
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, self.temp.name)
        for args in [
            (str(path), "--cli", "pi,pi"),
            (str(path), "--cli", "bad"),
            (str(path), "--timeout", "0"),
            (str(path), "--unknown", "x"),
            (str(path), "--effort"),
            (str(path / "missing"),),
        ]:
            with self.subTest(args=args):
                result = self.shell('compat_parse "$@" && compat_validate', *args)
                self.assertNotEqual(result.returncode, 0)

    def test_classification(self):
        for screen, expected in [
            ("Do you trust this folder?", "trust: interaction required"),
            ("Usage limit reached", "limit: usage limit reached"),
            ("You hit your usage limit", "limit: usage limit reached"),
            ("Limit exceeded", "limit: usage limit reached"),
            ("Rate limit reached", "limit: usage limit reached"),
            ("Rate limit exceeded", "limit: usage limit reached"),
            ("Rate limit hit", "limit: usage limit reached"),
            ("Too many requests", "limit: usage limit reached"),
            ("Quota exceeded", "limit: usage limit reached"),
            ("Authentication failed", "authentication: login required"),
            ("Authentication required", "authentication: login required"),
            ("Log in required", "authentication: login required"),
            ("Log in to continue", "authentication: login required"),
            ("Sign in required", "authentication: login required"),
            ("Sign in to continue", "authentication: login required"),
            ("Session expired", "authentication: login required"),
            ("Unauthorized", "authentication: login required"),
            ("Network error", "network: connection failed"),
            ("normal output", ""),
            ("Tip: When signed in with ChatGPT, use /usage to check your "
             "account usage and access available usage limit resets.", ""),
            ("Sign in with ChatGPT to check usage", ""),
            ("- Fixed connection failed messages in previous versions", ""),
        ]:
            with self.subTest(screen=screen):
                result = self.shell('compat_classify "$1"', screen)
                self.assertEqual(result.stdout, expected)

    def test_result_lines(self):
        for status, detail, expected in [
            ("OK", "3", "compat pi OK 3s\n"),
            ("FAIL", "ack: missing", "compat pi FAIL ack: missing\n"),
            ("INCONCLUSIVE", "limit: reached", "compat pi INCONCLUSIVE limit: reached\n"),
        ]:
            result = self.shell('compat_result pi "$1" "$2"', status, detail)
            self.assertEqual(result.stdout, expected)

    def test_lifecycle_with_fake_commands(self):
        package = Path(self.temp.name) / "package"
        binaries = package / "bin"
        binaries.mkdir(parents=True)
        scripts = {
            "crew": "#!/bin/sh\nexit 0\n",
            "kitty": "#!/bin/sh\nexec sleep 60\n",
            "kitten": r'''#!/usr/bin/env python3
import json
import sys
session = "11111111-1111-1111-1111-111111111111"
if "ls" in sys.argv:
    print(json.dumps([{"tabs": [{"windows": [
        {"id": 1, "user_vars": {}},
        {"id": 2, "pid": int(__import__("os").environ["FIXTURE_PID"]),
         "user_vars": {"crew_session": session}},
    ]}]}]))
''',
            "crew-nodes": r'''#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

cmd = sys.argv[1]
xdg = Path(os.environ["XDG_DATA_HOME"])
root = xdg.parent
Path(os.environ["FIXTURE_ROOT"]).write_text(str(root))
session = "11111111-1111-1111-1111-111111111111"
message = "22222222-2222-2222-2222-222222222222"
case = os.environ["FIXTURE_CASE"]
if cmd == "spawn":
    print("2")
elif cmd == "read":
    print("Usage limit reached" if case == "limit" else "COMPAT_READY")
elif cmd == "close":
    Path(os.environ["FIXTURE_CLOSE"]).write_text(
        "term-first" if Path(os.environ["FIXTURE_TERM"]).exists() else "close-first"
    )
elif cmd == "send":
    sys.stdin.read()
    if case == "ok":
        received = xdg / "crew/mailboxes" / session / "received"
        received.mkdir(parents=True, exist_ok=True)
        (received / (message + ".json")).write_text("{}")
        pending = Path(os.environ["CREW_INBOX"]) / "pending"
        pending.mkdir(parents=True, exist_ok=True)
        (pending / "notice.json").write_text(json.dumps({
            "from": session, "text": "done. Report: " + str(root / "report")
        }))
        (root / "child").touch()
        (xdg / "crew/metrics.jsonl").write_text(json.dumps({
            "node": "compat-pi", "cli_version": "fixture 1.0"
        }) + "\n")
    print("stored " + message)
''',
        }
        for name, content in scripts.items():
            path = binaries / name
            content = content.replace("#!/usr/bin/env python3", f"#!{sys.executable}")
            content = content.replace("#!/bin/sh", f"#!{shutil.which('bash')}")
            path.write_text(content)
            path.chmod(0o755)
        for case, status, expected in [
            ("ok", 0, r"^compat pi OK [0-9]+s\n$"),
            ("noack", 1, r"^compat pi FAIL ack: expected event missing\n$"),
            ("limit", 1, r"^compat pi INCONCLUSIVE limit: usage limit reached\n$"),
        ]:
            with self.subTest(case=case):
                marker = Path(self.temp.name) / (case + ".path")
                term_marker = Path(self.temp.name) / (case + ".term")
                close_marker = Path(self.temp.name) / (case + ".close")
                process = subprocess.Popen(
                    ["bash", "-c", "trap 'printf term > \"$1\"; exit' TERM; "
                     'printf "ready\\n"; while read -r line; do :; done',
                     "fixture", str(term_marker)],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                )
                self.assertEqual(process.stdout.readline(), "ready\n")
                reaper = threading.Thread(target=process.wait)
                reaper.start()
                env = self.env.copy()
                env.update(FIXTURE_CASE=case, FIXTURE_ROOT=str(marker),
                           FIXTURE_PID=str(process.pid), FIXTURE_TERM=str(term_marker),
                           FIXTURE_CLOSE=str(close_marker))
                try:
                    result = subprocess.run(
                        ["bash", str(SCRIPT), str(package), "--cli", "pi",
                         "--timeout", "3"],
                        env=env, text=True, capture_output=True, timeout=20,
                        check=False,
                    )
                finally:
                    if process.poll() is None:
                        process.terminate()
                    reaper.join(timeout=5)
                    process.stdin.close()
                    process.stdout.close()
                self.assertEqual(close_marker.read_text(), "term-first")
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertRegex(result.stdout, expected)
                run_root = Path(marker.read_text())
                self.assertFalse((run_root / "xdg").exists())
                if case == "ok":
                    self.assertFalse(run_root.exists())
                    self.assertIn("compat pi version fixture 1.0", result.stderr)

    def test_invalid_invocation_exits_nonzero(self):
        result = subprocess.run(
            ["bash", str(SCRIPT), str(Path(self.temp.name) / "missing")],
            env=self.env, text=True, capture_output=True, check=False,
        )
        self.assertEqual(result.returncode, 2)


if __name__ == "__main__":
    unittest.main()
