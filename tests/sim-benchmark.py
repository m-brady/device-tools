"""Count idb launches for repeatable native UI cases without a device.
Usage: python3 -B tests/sim-benchmark.py [path/to/ios/scripts]
The printed times are fixture overhead, not estimates of device latency.
"""
import collections
import contextlib
import io
import json
import subprocess
import sys
import time
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, sys.argv[1] if len(sys.argv) > 1 else str(Path(__file__).resolve().parents[1] / "ios/scripts"))
import navigator
import screen_mapper


def frame(y, h):
    return {"x": 0, "y": y, "width": 402, "height": h}


def button(name, y):
    return {"type": "Button", "AXLabel": name, "AXUniqueId": name.lower(), "frame": frame(y, 40)}


def run_case(label, argv, bars=True):
    counts = collections.Counter()
    children = [button("Details", 200)]
    if bars:
        children.extend([{"type": "Group", "role_description": "Nav bar", "frame": frame(60, 44)},
                         {"type": "Group", "AXLabel": "Tab Bar", "frame": frame(800, 50)}])
    root = {"type": "Window", "frame": frame(0, 874), "children": children}

    def run(cmd, **kwargs):
        assert cmd[:2] == ["idb", "ui"], cmd
        op = cmd[2]
        counts[op] += 1
        result = root
        if op == "describe-point":
            result = button("Settings", 60) if int(cmd[4]) < 400 else button("History", 800)
        if op == "tap":
            root["children"] = [button("Close", 90)]
        return subprocess.CompletedProcess(cmd, 0, json.dumps(result))

    # Older revisions launched the point probes with Popen.
    class Probe:
        def __init__(self, cmd, **kwargs):
            self.stdout = run(cmd).stdout
            self.returncode = 0

        def communicate(self, **kwargs):
            return self.stdout, ""

    started = time.perf_counter()
    with patch.object(subprocess, "run", run), patch.object(subprocess, "Popen", Probe), \
            patch.object(sys, "argv", ["navigator.py", "--udid", "fake", *argv]), \
            contextlib.redirect_stdout(io.StringIO()):
        try:
            if argv:
                navigator.main()
            else:
                screen_mapper.ScreenMapper("fake").get_accessibility_tree()
            code = 0
        except SystemExit as exc:
            code = exc.code
    assert code == (1 if label == "miss" else 0), (label, code)
    print(f"{label:16} {code} {sum(counts.values()):3} {(time.perf_counter()-started)*1000:6.1f} {dict(counts)}")


if __name__ == "__main__":
    print("case             rc idb  wall-ms (mock)  calls")
    run_case("plain map", [], False)
    run_case("two-bar map", [])
    run_case("ID tap", ["--find-id", "details", "--tap"])
    run_case("text tap", ["--find-text", "Details", "--tap"])
    run_case("bar tap", ["--find-id", "settings", "--tap"])
    run_case("tab tap", ["--find-exact", "History", "--tap"])
    run_case("miss", ["--find-id", "missing"])
    if "--expect-id" in Path(navigator.__file__).read_text():
        run_case("tap + verify", ["--find-id", "details", "--tap", "--expect-id", "close"])
