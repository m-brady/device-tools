"""Offline CLI checks. Optionally pass the path to another simulator scripts folder."""
import os
import subprocess
from copy import deepcopy
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, sys.argv.pop(1) if len(sys.argv) > 1 else str(Path(__file__).resolve().parents[1] / "ios/scripts"))
import navigator
from common import idb_utils

OTHER = {"type": "Window", "children": [{"type": "Button", "AXLabel": "Back"}]}
BUTTON = {"type": "Button", "AXLabel": "Save", "enabled": False,
          "frame": {"x": 20, "y": 10, "width": 40, "height": 20}}
PRESENT = {"type": "Window", "children": [BUTTON]}


class Checks(unittest.TestCase):
    def check(self, trees, flags, reason=None, selector=("--find-exact", "Save")):
        argv = ["navigator.py", "--udid", "fake", *selector, *flags]
        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, SIM_ARTIFACT_DIR=folder), \
                patch.object(sys, "argv", argv), patch.object(navigator.time, "sleep"), \
                patch.object(navigator, "get_device_screen_size", return_value=(402, 874)), \
                patch.object(navigator, "get_accessibility_tree", side_effect=trees):
            if reason:
                with self.assertRaises(SystemExit) as result:
                    navigator.main()
                self.assertEqual(result.exception.code, 1)
                self.assertEqual((Path(folder) / ".reason").read_text(), reason)
            else:
                navigator.main()

    def test_appears(self):
        self.check([OTHER, PRESENT], ["--wait-for", "2"])

    def test_gone(self):
        self.check([PRESENT, OTHER], ["--wait-gone", "2"])

    def test_disabled_is_present(self):
        self.check([PRESENT], ["--wait-gone", "0"], "still-present")

    def test_empty_is_inconclusive(self):
        self.check([{}], ["--wait-gone", "0"], "empty-tree")

    def test_missing(self):
        self.check([OTHER], ["--assert-visible"], "not-found")

    def test_offscreen(self):
        with patch.dict(BUTTON["frame"], y=900):
            self.check([PRESENT], ["--assert-visible"], "off-screen")

    def test_visible(self):
        self.check([PRESENT], ["--assert-visible"])


    def test_transient_empty(self):
        self.check([{}, PRESENT], ["--wait-for", "2"])
        self.check([{}, PRESENT, OTHER], ["--wait-gone", "2"])

    def test_zero_and_missing_frame(self):
        with patch.dict(BUTTON["frame"], width=0):
            self.check([PRESENT], ["--assert-visible"], "zero-frame")
        with patch.dict(BUTTON, frame={}):
            self.check([PRESENT], ["--assert-visible"], "missing-frame")

    def test_incomplete_bar_never_proves_absence(self):
        with patch.object(navigator, "fill_empty_bars", return_value=False):
            self.check([OTHER], ["--wait-gone", "0"], "incomplete-tree")

    def test_idb_errors(self):
        self.check([SystemExit(1)], ["--tap"], "tree-error")
        self.check([SystemExit(1)], ["--list"], "tree-error")
        self.check([subprocess.TimeoutExpired("idb", 1)], ["--wait-gone", "1"], "read-timeout")

    def test_transient_read_failure_does_not_repeat_tap(self):
        start = {"children": [dict(BUTTON, enabled=True)]}
        end = {"children": [dict(BUTTON, AXUniqueId="title")]}
        with patch.object(navigator.Navigator, "tap_at", return_value=True) as tap:
            self.check([start, SystemExit(1), OSError("lost connection"), end],
                       ["--tap", "--expect-id", "title"])
            tap.assert_called_once_with(40, 20)

    def test_failed_read_never_proves_absence(self):
        self.check([SystemExit(1)], ["--wait-gone", "0"], "tree-error")
        self.check([OSError()], ["--wait-for", "0"], "tree-error")
        with patch.object(navigator, "fill_empty_bars", side_effect=[OSError(), True]) as fill:
            self.check([OTHER, OTHER], ["--wait-gone", "1"])
            self.assertEqual(fill.call_count, 2)

    def test_eager_probes_share_tree_deadline(self):
        deadline = navigator.time.monotonic() + 3
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "{}")),                 patch.object(idb_utils, "fill_empty_bars") as fill:
            idb_utils.get_accessibility_tree("fake", deadline=deadline)
            fill.assert_called_once_with({}, "fake", deadline=deadline)

    def test_combined_lookup_tap_and_verification_share_five_seconds(self):
        clock = [10.0]
        def slow_lookup():
            clock[0] += 3
            yield {"children": [dict(BUTTON, enabled=True)]}
            clock[0] += 2
            yield OTHER

        def dispatch(*args, **kwargs):
            self.assertEqual(kwargs["timeout"], 2)
            clock[0] += 1

        with patch.object(navigator.time, "monotonic", side_effect=lambda: clock[0]),                 patch.object(subprocess, "run", side_effect=dispatch) as tap:
            self.check(slow_lookup(), ["--tap", "--expect-id", "title"], "not-found")
            tap.assert_called_once()

    def test_expired_lookup_cannot_dispatch(self):
        clock = [0]
        def expired():
            clock[0] += 6
            yield {"children": [dict(BUTTON, enabled=True)]}
        with patch.object(navigator.time, "monotonic", side_effect=lambda: clock[0]),                 patch.object(subprocess, "run") as tap:
            self.check(expired(), ["--tap", "--expect-id", "title"], "read-timeout")
            tap.assert_not_called()

    def test_tap_timeout_never_replays(self):
        with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("idb", 1)) as tap:
            self.check([], ["--tap-at", "31,27", "--expect-id", "title"], "tap-timeout", selector=())
            tap.assert_called_once()

    def test_tap_once_even_if_expectation_fails(self):
        start = {"children": [dict(BUTTON, enabled=True)]}
        with patch.object(navigator.Navigator, "tap_at", return_value=True) as tap:
            self.check([start, OTHER], ["--tap", "--expect-id", "title", "--wait", "0"], "not-found")
            tap.assert_called_once_with(40, 20)

    def test_invalid_frame_cannot_dispatch(self):
        with patch.object(navigator.Navigator, "tap_at") as tap:
            self.check([{"children": [dict(BUTTON, enabled=True, frame={})]}],
                       ["--tap", "--expect-id", "title"], "missing-frame")
            tap.assert_not_called()

    def test_fresh_tree_after_tap(self):
        start = {"children": [dict(BUTTON, enabled=True)]}
        end = {"children": [dict(BUTTON, AXUniqueId="title")]}
        with patch.object(navigator.Navigator, "tap_at", return_value=True) as tap:
            self.check([start, {}, OTHER, end], ["--tap", "--expect-id", "title"])
            tap.assert_called_once()

    def test_coordinate_tap_then_absence(self):
        with patch.object(navigator.Navigator, "tap_at", return_value=True) as tap:
            self.check([{}, OTHER], ["--tap-at", "31,27", "--expect-gone-id", "sheet"], selector=())
            tap.assert_called_once_with(31, 27)

    def test_failed_tap_never_verifies(self):
        with patch.object(navigator.Navigator, "tap_at", return_value=False) as tap:
            self.check([], ["--tap-at", "31,27", "--expect-id", "sheet"], "tap-failed", selector=())
            tap.assert_called_once()

    def test_invalid_combinations_never_dispatch(self):
        with patch.object(navigator.Navigator, "tap_at") as tap, patch("sys.stderr"):
            for flags in (["--tap-at", "1,2", "--expect-id", "x", "--wait", "6"],
                          ["--tap-at", "1,2", "--expect-id", "x", "--tap-count", "2"],
                          ["--tap", "--expect-id", "x"], ["--wait", "1"],
                          ["--tap-at", "1,2", "--expect-id", ""]):
                with patch.object(sys, "argv", ["navigator.py", "--udid", "fake", *flags]):
                    with self.assertRaises(SystemExit) as failure:
                        navigator.main()
                    self.assertEqual(failure.exception.code, 2)
            tap.assert_not_called()

    def test_current_root_size_replaces_cached_dimensions(self):
        root = {"children": [BUTTON], "frame": {"x": 0, "y": 0, "width": 402, "height": 874}}
        rotated = deepcopy(root)
        rotated["frame"].update(width=874, height=402)
        with patch.object(navigator, "get_accessibility_tree", side_effect=[root, rotated]),                 patch.object(navigator, "get_device_screen_size") as extra:
            nav = navigator.Navigator("fake")
            nav.get_accessibility_tree()
            self.assertEqual(nav.screen_size(), (402, 874))
            nav.get_accessibility_tree(force_refresh=True)
            self.assertEqual(nav.screen_size(), (874, 402))
            extra.assert_not_called()

    def test_safe_match_skips_probes(self):
        tree = {"children": [dict(BUTTON, enabled=True), {"type": "Group", "AXLabel": "Tab Bar"}]}
        with patch.object(navigator, "get_accessibility_tree", return_value=tree),                 patch.object(navigator, "fill_empty_bars") as probes:
            self.assertEqual(navigator.Navigator("fake").find_element(text="Save").label, "Save")
            probes.assert_not_called()

    def test_bar_precedence_and_index(self):
        bar = {"type": "Group", "role_description": "Nav bar"}
        first = dict(BUTTON, enabled=True, AXUniqueId="bar")
        second = dict(BUTTON, enabled=True, AXUniqueId="body")

        def fill(tree, udid, **kwargs):
            bar["children"] = [first]
            return True

        for children in ([bar, second], [dict(second, AXLabel="Save copy"), bar]):
            bar.pop("children", None)
            with patch.object(navigator, "get_accessibility_tree", return_value={"children": children}),                     patch.object(navigator, "fill_empty_bars", side_effect=fill):
                nav = navigator.Navigator("fake")
                self.assertEqual(nav.find_element(text="Save").identifier, "bar")
                self.assertEqual(nav.find_element(text="Save", index=1).identifier, "body")

    def test_id_scans_past_an_empty_bar(self):
        bar = {"type": "Group", "role_description": "Nav bar"}
        body = dict(BUTTON, enabled=True, AXUniqueId="body")

        def fill(tree, udid, **kwargs):
            bar["children"] = [dict(BUTTON, enabled=True, AXUniqueId="bar")]
            return True

        with patch.object(navigator, "get_accessibility_tree", return_value={"children": [bar, body]}), \
                patch.object(navigator, "fill_empty_bars", side_effect=fill) as probes:
            nav = navigator.Navigator("fake")
            self.assertEqual(nav.find_element(identifier="body").identifier, "body")
            probes.assert_not_called()
            self.assertEqual(nav.find_element(identifier="bar").identifier, "bar")
            self.assertIsNone(nav.find_element(identifier="missing"))
            probes.assert_called_once()



if __name__ == "__main__":
    unittest.main()
