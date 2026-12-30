"""Offline checks of ios/scripts/common/idb_client.py and its fallback to the idb command.

A fake idb package in a temporary virtual environment stands in for Homebrew's, so the
real helper process, its pipes and its fallbacks run, with no device and no idb. The fake
writes one line per call: `cli ...` for a command, `rpc ...` for a call on the client.
"""
import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
import venv
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ios/scripts"))
import navigator
import screen_mapper
from common import idb_client, idb_utils

UDID = "00000000-1111-2222-3333-444444444444"

TREE = '''
import json, os
def frame(x, y, w, h): return {"x": x, "y": y, "width": w, "height": h}
def button(name, x, y): return {"type": "Button", "AXLabel": name, "AXUniqueId": name.lower(), "frame": frame(x, y, 40, 40)}
TREE = json.dumps([{"type": "Window", "frame": frame(0, 0, 402, 874), "children": [
    button("Details", 10, 200),
    {"type": "Group", "role_description": "Nav bar", "frame": frame(0, 60, 402, 44)},
    {"type": "Group", "AXLabel": "Tab Bar", "frame": frame(0, 800, 402, 50)}]}])
def point(x, y):
    left = x < 200
    return json.dumps(button(("Back" if left else "Settings") if y < 400 else ("Today" if left else "History"), 0 if left else 300, y))
def log(line):
    with open(os.environ["FAKE_LOG"], "a") as out: out.write(line + "\\n")
MODE = os.environ.get("FAKE_MODE", "")
'''

FILES = {
    "idb/__init__.py": "",
    "idb/fake.py": TREE,
    "idb/common/__init__.py": "",
    "idb/common/types.py": '''
from dataclasses import dataclass
class IdbException(Exception): pass
@dataclass(frozen=True)
class AccessibilityInfoOptions:
    nested: bool = False
@dataclass(frozen=True)
class AccessibilityPoint:
    x: int
    y: int
''',
    "idb/grpc/__init__.py": "",
    "idb/grpc/client.py": '''
import asyncio, os
from types import SimpleNamespace
from idb.common.types import IdbException
from idb.fake import MODE, TREE, log, point
print("noise on stdout")
if MODE == "import-error": raise ImportError("moved")
if MODE == "old-python": del asyncio.TaskGroup
class Client:
    if MODE == "renamed":
        async def press(self, x, y): pass
    elif MODE == "new-signature":
        async def tap(self, point): log("rpc tap")
    else:
        async def tap(self, x, y, duration=None):
            log(f"rpc tap {x} {y}")
            if MODE == "tap-error": raise IdbException("refused")
            if MODE == "tap-dies": os._exit(1)
            if MODE == "tap-hangs": await asyncio.sleep(60)
    async def accessibility_info(self, target, options):
        log("rpc describe-all" if target is None else f"rpc describe-point {target.x} {target.y}")
        if MODE == "read-dies": os._exit(1)
        if MODE == "read-hangs": await asyncio.sleep(60)
        if target is None:
            assert options.nested
            return SimpleNamespace(json=TREE)
        if MODE == "one-point-fails" and target.x == 18: raise IdbException("no element")
        # Later requests answer first.
        await asyncio.sleep((402 - target.x) / 20000)
        return SimpleNamespace(json=point(target.x, target.y))
''',
    "idb/grpc/management.py": '''
import asyncio, os
from contextlib import asynccontextmanager
from idb.common.types import IdbException
from idb.grpc.client import Client
from idb.fake import MODE, log
class ClientManager:
    def __init__(self, companion_path=None): self.companion_path = companion_path
    @asynccontextmanager
    async def from_udid(self, udid):
        if MODE == "refused": raise IdbException("Failed to connect")
        if MODE == "cold" and self.companion_path is None: raise IdbException("no companion executable")
        lock = os.environ["FAKE_LOG"] + ".lock"
        open(lock, "w").close()
        try:
            if MODE == "connect-hangs": await asyncio.sleep(60)
        finally:
            os.unlink(lock)
        log(f"connect {udid} {self.companion_path}")
        yield Client()
''',
    "idb/cli/__init__.py": "",
    "idb/cli/command_tree.py": 'def get_default_companion_path(): return "/fake/idb_companion"\n',
}

COMMAND = '''#!{python}
import sys
from idb.fake import MODE, TREE, log, point
args = sys.argv[1:]
log("cli " + " ".join(args[1:]))
if MODE == "refused" and args[1] == "describe-all":
    print("Failed to connect", file=sys.stderr)
    sys.exit(1)
if args[1] == "describe-all": print(TREE)
if args[1] == "describe-point": print(point(int(args[2]), int(args[3])))
'''


class Checks(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        cls.root = Path(folder.name).resolve()
        venv.create(cls.root / "env", with_pip=False)
        python = cls.root / "env/bin/python3"
        site = Path(subprocess.run([python, "-c", "import site; print(site.getsitepackages()[0])"],
                                   capture_output=True, text=True, check=True).stdout.strip())
        for name, text in FILES.items():
            (site / name).parent.mkdir(parents=True, exist_ok=True)
            (site / name).write_text(text)
        cls.command = cls.root / "bin/idb"
        cls.command.parent.mkdir()
        cls.python = python

    def setUp(self):
        self.command.write_text(COMMAND.format(python=self.python))
        self.command.chmod(0o755)
        self.log = self.root / f"{self.id()}.log"
        self.mode("")
        self.addCleanup(self.stop_helpers)

    def stop_helpers(self):
        for helper in idb_client._helpers.values():
            if helper:
                helper.stop()
        idb_client._helpers.clear()

    def mode(self, mode, **more):
        environ = patch.dict(os.environ, {"FAKE_LOG": str(self.log), "FAKE_MODE": mode, "SIM_IDB_CLIENT": "",
                                          "PATH": f"{self.command.parent}:/usr/bin:/bin", **more})
        environ.start()
        self.addCleanup(environ.stop)

    def calls(self, prefix=""):
        lines = self.log.read_text().splitlines() if self.log.exists() else []
        return [line for line in lines if line.startswith(prefix)]

    def navigate(self, *argv, reason=None):
        """Run navigator.py, and return what it prints on stdout and stderr."""
        out, err = io.StringIO(), io.StringIO()
        with patch.object(sys, "argv", ["navigator.py", "--udid", UDID, *argv]), \
                patch.dict(os.environ, SIM_ARTIFACT_DIR=str(self.root)), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            if reason is None:
                navigator.main()
            else:
                with self.assertRaises(SystemExit) as result:
                    navigator.main()
                self.assertEqual(result.exception.code, 1)
                self.assertEqual((self.root / ".reason").read_text(), reason)
        return out.getvalue(), err.getvalue()

    def screen_map(self):
        return screen_mapper.ScreenMapper(UDID).get_accessibility_tree()

    def test_map_uses_one_connection_and_equals_the_commands(self):
        tree = self.screen_map()
        self.assertEqual(self.calls("connect"), [f"connect {UDID} None"])
        self.assertEqual(len(self.calls("rpc")), 23)
        self.assertEqual(self.calls("cli"), [])
        self.log.unlink()
        self.mode("", SIM_IDB_CLIENT="cli")
        self.assertEqual(json.dumps(self.screen_map()), json.dumps(tree))
        self.assertEqual(len(self.calls("cli")), 23)
        self.assertEqual(self.calls("rpc") + self.calls("connect"), [])
        self.assertEqual([[b["AXLabel"] for b in bar["children"]] for bar in tree["children"][1:]],
                         [["Back", "Settings"], ["Today", "History"]])

    def test_bar_tap_output_is_the_same_on_both_paths(self):
        first = self.navigate("--find-exact", "History", "--tap")
        self.assertEqual(self.calls("rpc tap"), ["rpc tap 320 840"])
        self.assertEqual(len(self.calls("connect")), 1)
        self.assertEqual(self.calls("cli"), [])
        self.mode("", SIM_IDB_CLIENT="cli")
        self.assertEqual(self.navigate("--find-exact", "History", "--tap"), first)
        self.assertEqual(self.calls("cli tap"), [f"cli tap 320 840 --udid {UDID}"])

    def test_multi_tap(self):
        self.navigate("--tap-at", "5,6", "--tap-count", "2")
        self.assertEqual(self.calls("rpc"), ["rpc describe-point 1 1", "rpc tap 5 6", "rpc tap 5 6"])
        self.assertEqual(self.calls("cli"), [])

    def test_companion_not_running_is_started_as_the_command_does(self):
        self.mode("cold")
        self.screen_map()
        self.assertEqual(self.calls("connect"), [f"connect {UDID} /fake/idb_companion"])
        self.assertEqual(self.calls("cli"), [])

    def test_changed_api_falls_back(self):
        for mode in ("import-error", "old-python", "renamed", "new-signature"):
            with self.subTest(mode):
                self.mode(mode)
                self.navigate("--find-exact", "History", "--tap")
                self.assertEqual(self.calls("rpc"), [])
                self.assertEqual(len(self.calls("cli")), 24)
                self.log.unlink()
                self.stop_helpers()

    def test_old_python_never_takes_a_tap(self):
        # The helper must give up before it says ready, or the tap counts as sent.
        self.mode("old-python")
        self.assertIsNone(idb_client.tap(UDID, 1, 2))
        self.assertEqual(self.calls("rpc"), [])

    def test_idb_that_names_no_python_falls_back(self):
        for line in ("#!/bin/bash", "#!/usr/bin/env python3", "#!/opt/homebrew/Cellar/idb-cli/0/libexec/bin/python", ""):
            with self.subTest(line):
                self.command.write_text(line + "\n")
                self.assertIsNone(idb_client.describe_all(UDID, True))
                self.assertIsNone(idb_client.tap(UDID, 1, 2))
                self.stop_helpers()
        self.command.unlink()
        self.assertIsNone(idb_client.describe_all(UDID, True))
        self.assertEqual(self.calls(), [])

    def test_python_without_idb_falls_back(self):
        self.command.write_text(f"#!{sys.executable}\n")
        with patch.object(idb_client, "idb_python", return_value=sys.executable):
            self.assertIsNone(idb_client.describe_all(UDID, True))

    def test_failed_connection_reports_the_commands_error(self):
        self.mode("refused")
        err = io.StringIO()
        with contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as result:
            idb_utils.get_accessibility_tree(UDID)
        self.assertEqual(result.exception.code, 1)
        self.assertEqual(err.getvalue(), "Error: Failed to get accessibility tree: Failed to connect\n\n")
        self.assertEqual(len(self.calls("cli")), 1)

    def test_other_targets_use_the_command(self):
        for udid in (None, "", "fake", "booted"):
            self.assertIsNone(idb_client.describe_all(udid, True))
        self.assertEqual(self.calls(), [])

    def test_read_that_loses_the_helper_is_asked_again(self):
        self.mode("read-dies")
        self.screen_map()
        self.assertEqual(len(self.calls("rpc")), 1)
        self.assertEqual(len(self.calls("cli")), 23)

    def test_one_failed_point_is_asked_again(self):
        self.mode("one-point-fails")
        self.screen_map()
        self.assertEqual(sorted(line.split()[2] for line in self.calls("cli")), ["18", "18"])

    def test_failed_tap_is_never_repeated(self):
        for mode in ("tap-error", "tap-dies"):
            with self.subTest(mode):
                self.mode(mode)
                out, _ = self.navigate("--tap-at", "5,6", reason="tap-failed")
                self.assertEqual(out, "Failed to tap at (5, 6)\n")
                self.assertEqual(self.calls("rpc tap") + self.calls("cli"), ["rpc tap 5 6"])
                self.log.unlink()
                self.stop_helpers()

    def test_tap_past_the_deadline_stops_the_helper_and_is_never_repeated(self):
        self.mode("tap-hangs")
        self.assertEqual(self.navigate("--find-id", "details", "--find-type", "Button", "--index", "0",
                                       "--tap", "--expect-id", "x", reason="tap-timeout")[1],
                         "Tap timed out. Inspect the screen before retrying.\n")
        self.assertEqual(self.calls("cli"), [])
        self.assertEqual(len(self.calls("rpc tap")), 1)

    def test_deadlines_end_a_hung_read_or_connection_and_leave_no_lock(self):
        for mode in ("read-hangs", "connect-hangs"):
            with self.subTest(mode):
                self.mode(mode)
                with self.assertRaises(subprocess.TimeoutExpired):
                    idb_utils.get_accessibility_tree(UDID, deadline=time.monotonic() + 1.5)
                self.assertEqual(self.calls("cli"), [])
                self.assertFalse(Path(f"{self.log}.lock").exists())
                self.stop_helpers()

    def test_connection_that_hangs_without_a_deadline_falls_back(self):
        self.mode("connect-hangs")
        with patch.object(idb_client, "START_LIMIT", 1):
            self.screen_map()
        self.assertEqual(len(self.calls("cli")), 23)

    def test_helper_ends_with_the_script(self):
        code = ("import sys; sys.path.insert(0, sys.argv[1]); from common import idb_client as c; "
                "c.describe_all(sys.argv[2], True); print(c._helpers[sys.argv[2]].process.pid)")
        scripts = str(Path(idb_client.__file__).resolve().parents[1])
        pid = int(subprocess.run([sys.executable, "-B", "-c", code, scripts, UDID],
                                 capture_output=True, text=True, check=True).stdout)
        for _ in range(100):
            if subprocess.run(["ps", "-p", str(pid)], capture_output=True).returncode:
                return
            time.sleep(0.05)
        self.fail("the helper is still running")

    def test_debug_names_the_reason(self):
        self.mode("import-error", SIM_IDB_CLIENT="debug")
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertIsNone(idb_client.describe_all(UDID, True))
        self.assertIn("reading with the idb command: ImportError: moved", err.getvalue())


if __name__ == "__main__":
    unittest.main()
