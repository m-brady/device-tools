"""Offline checks of app_launcher.py, keyboard.py and gesture.py: which commands each one runs.
Usage: python3 -B tests/sim-scripts.py [path/to/ios/scripts]
"""
import contextlib
import io
import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, sys.argv.pop(1) if len(sys.argv) > 1 else str(Path(__file__).resolve().parents[1] / "ios/scripts"))
import app_launcher
import gesture
import keyboard

SCREEN = json.dumps([{"type": "Application", "frame": {"x": 0, "y": 0, "width": 402, "height": 874}}])
NOT_RUNNING = "Simulator device failed to terminate app.\nfound nothing to terminate\n"


class Checks(unittest.TestCase):
    def run_script(self, module, *argv, fail=None):
        """Run a script's main(). Returns (exit status, output, commands). fail: stderr of a failing command."""
        calls = []

        def run(cmd, **kwargs):
            calls.append(cmd)
            if fail is not None:
                raise subprocess.CalledProcessError(3, cmd, output="", stderr=fail)
            return subprocess.CompletedProcess(cmd, 0, SCREEN if "describe-all" in cmd else "app: 42\n", "")

        out, code = io.StringIO(), 0
        with patch.object(subprocess, "run", run), patch("time.sleep") as self.sleep, \
                patch.object(sys, "argv", ["script", "--udid", "U", *argv]), contextlib.redirect_stdout(out):
            try:
                module.main()
            except SystemExit as exc:
                code = exc.code
        return code, out.getvalue().strip(), calls

    # app_launcher.py

    def test_restart_is_one_call_without_a_sleep(self):
        code, out, calls = self.run_script(app_launcher, "--restart", "app")
        self.assertEqual((code, out), (0, "Restarted app"))
        self.assertEqual(calls, [["xcrun", "simctl", "launch", "--terminate-running-process", "U", "app"]])
        self.sleep.assert_not_called()

    def test_failed_restart_fails(self):
        self.assertEqual(self.run_script(app_launcher, "--restart", "app", fail="no app")[:2],
                         (1, "Failed to restart app"))

    def test_launch_keeps_a_running_app(self):
        self.assertEqual(self.run_script(app_launcher, "--launch", "app"),
                         (0, "Launched app (PID: 42)", [["xcrun", "simctl", "launch", "U", "app"]]))

    def test_terminate(self):
        self.assertEqual(self.run_script(app_launcher, "--terminate", "app")[:2], (0, "Terminated app"))
        self.assertEqual(self.run_script(app_launcher, "--terminate", "app", fail=NOT_RUNNING)[:2],
                         (0, "Not running: app"))
        self.assertEqual(self.run_script(app_launcher, "--terminate", "app", fail="Invalid device")[:2],
                         (1, "Failed to terminate app"))

    # keyboard.py

    def test_repeated_key_is_one_call(self):
        code, out, calls = self.run_script(keyboard, "--key", "delete", "--count", "21")
        self.assertEqual((code, out), (0, "Pressed delete (21x)"))
        self.assertEqual(calls, [["idb", "ui", "key-sequence", *["42"] * 21, "--udid", "U"]])
        self.sleep.assert_not_called()

    def test_single_key(self):
        self.assertEqual(self.run_script(keyboard, "--key", "return")[2],
                         [["idb", "ui", "key", "40", "--udid", "U"]])

    def test_repeated_key_code_and_unknown_key(self):
        self.assertEqual(self.run_script(keyboard, "--key", "42", "--count", "2")[2],
                         [["idb", "ui", "key-sequence", "42", "42", "--udid", "U"]])
        code, _, calls = self.run_script(keyboard, "--key", "nope", "--count", "2")
        self.assertEqual((code, calls), (1, []))

    # gesture.py

    def test_coordinate_gestures_never_read_the_screen(self):
        self.assertEqual(self.run_script(gesture, "--swipe-from", "100,500", "--swipe-to", "100,100")[2],
                         [["idb", "ui", "swipe", "100", "500", "100", "100", "--duration", "0.3", "--udid", "U"]])
        self.assertEqual(self.run_script(gesture, "--long-press", "200,300")[2],
                         [["idb", "ui", "tap", "200", "300", "--duration", "2.0", "--udid", "U"]])

    def test_screenshot_coords_read_the_screen_once(self):
        _, _, calls = self.run_script(gesture, "--swipe-from", "300,900", "--swipe-to", "300,600", "--screenshot-coords",
                                      "--screenshot-width", "603", "--screenshot-height", "1311")
        self.assertEqual([c[2] for c in calls], ["describe-all", "swipe"])
        self.assertEqual(calls[1][3:7], ["200", "600", "200", "400"])

    def test_scroll_reads_the_screen_once(self):
        _, out, calls = self.run_script(gesture, "--scroll", "down")
        self.assertEqual(out, "Scrolled down (3x)")
        self.assertEqual([c[2] for c in calls], ["describe-all", "swipe", "swipe", "swipe"])


if __name__ == "__main__":
    unittest.main()
