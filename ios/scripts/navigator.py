#!/usr/bin/env python3
"""
iOS Simulator Navigator - Smart Element Finder and Interactor

Finds and interacts with UI elements using accessibility data.
Prioritizes structured navigation over pixel-based interaction.

This script is the core automation tool for iOS simulator navigation. It finds
UI elements by text, type, or accessibility ID and performs actions on them
(tap, enter text). Uses semantic element finding instead of fragile pixel coordinates.

Key Features:
- Find elements by text (fuzzy or exact matching)
- Find elements by type (Button, TextField, etc.)
- Find elements by accessibility identifier
- Tap elements at their center point
- Enter text into text fields
- List all tappable elements on screen
- Automatic element caching for performance

Usage Examples:
    # Find and tap a button by text
    python scripts/navigator.py --find-text "Login" --tap --udid <device-id>

    # Enter text into first text field
    python scripts/navigator.py --find-type TextField --index 0 --enter-text "username" --udid <device-id>

    # Tap element by accessibility ID
    python scripts/navigator.py --find-id "submitButton" --tap --udid <device-id>

    # List all interactive elements
    python scripts/navigator.py --list --udid <device-id>

    # Tap at specific coordinates (fallback) - "X,Y" or X Y both work
    python scripts/navigator.py --tap-at 200,400 --udid <device-id>
    python scripts/navigator.py --tap-at 200 400 --udid <device-id>

Output Format:
    Tapped: Button "Login" at (320, 450)
    Entered text in: TextField "Username"
    Not found: text='Submit'

Navigation Priority (best to worst):
    1. Find by accessibility label/text (most reliable)
    2. Find by element type + index (good for forms)
    3. Find by accessibility ID (precise but app-specific)
    4. Tap at coordinates (last resort, fragile)

Technical Details:
- Uses IDB's accessibility tree via `idb ui describe-all --json --nested`
- Caches tree for multiple operations (call with force_refresh to update)
- Finds elements by parsing tree recursively
- Calculates tap coordinates from element frame center
- Reads and taps over one connection (common/idb_client.py), else with `idb` commands
- Uses `idb ui tap` for tapping, `idb ui text` for text entry
- Extracts data from AXLabel, AXValue, and AXUniqueId fields
"""

from __future__ import annotations

import argparse
import math
import os
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path

from common import idb_client
from common.idb_utils import fill_empty_bars, is_empty_bar, remaining
from common import (
    get_accessibility_tree,
    get_device_screen_size,
    parse_coords,
    resolve_udid,
    transform_screenshot_coords,
)


# A tap on one of these does something.
TAPPABLE_TYPES = {
    "Button",
    "Cell",
    "Link",
    "PopUpButton",
    "RadioButton",
    "SecureTextField",
    "Switch",
    "TextField",
}
# A tap on one of these lands on text or a container, so it does nothing.
INERT_TYPES = {"Group", "Other", "StaticText"}


@dataclass
class Element:
    """Represents a UI element from accessibility tree."""

    type: str
    label: str | None
    value: str | None
    identifier: str | None
    frame: dict[str, float]
    traits: list[str]
    enabled: bool = True

    @property
    def frame_error(self):
        if not all(isinstance(self.frame.get(k), (int, float)) and math.isfinite(self.frame[k])
                   for k in ("x", "y", "width", "height")):
            return "missing-frame"
        if self.frame["width"] <= 0 or self.frame["height"] <= 0:
            return "zero-frame"
        return None

    @property
    def center(self) -> tuple[int, int]:
        """Calculate center point for tapping."""
        x = int(self.frame["x"] + self.frame["width"] / 2)
        y = int(self.frame["y"] + self.frame["height"] / 2)
        return (x, y)

    @property
    def description(self) -> str:
        """Human-readable description."""
        label = self.label or self.value or self.identifier or "Unnamed"
        return f'{self.type} "{label}"'


class TreeReadError(Exception):
    """An idb read failed. Only the verification loop may retry it."""


class Navigator:
    """Navigates iOS apps using accessibility data."""

    def __init__(self, udid: str | None = None):
        """Initialize navigator with optional device UDID."""
        self.udid = udid
        self._tree_cache = None
        self._screen_size = None
        self.deadline = None
        self._enriched = False
        self.complete = True

    def screen_size(self) -> tuple[int, int]:
        """Device viewport (width, height) in points, cached. Same coordinate
        space as element frames (both come from the accessibility tree)."""
        if self._screen_size is None:
            self._screen_size = get_device_screen_size(self.udid, deadline=self.deadline)
        return self._screen_size

    def viewport_check(self, element: "Element") -> tuple[bool, str]:
        """Is the element's tap point inside the visible viewport?

        An element resolved from the accessibility tree can report a frame
        whose center lies outside the screen bounds (e.g. a row scrolled below
        the fold). Tapping that point lands on whatever IS at that screen
        position — a silent wrong-action footgun. Returns (in_viewport, reason).
        """
        width, height = self.screen_size()
        x, y = element.center
        if not (0 <= x < width and 0 <= y < height):
            # gesture.py --scroll names the way the view moves: down shows what is below.
            if y >= height:
                how = "`gesture.py --scroll down`"
            elif y < 0:
                how = "`gesture.py --scroll up`"
            else:
                how = "a sideways `gesture.py --swipe-from X,Y --swipe-to X,Y`"
            return (
                False,
                f"off-screen: {element.description} center {element.center} is outside "
                f"the {width}x{height} viewport. Scroll it into view first ({how}), "
                f"then re-run. Pass --force to tap anyway.",
            )
        return (True, "")

    def get_accessibility_tree(self, force_refresh: bool = False) -> dict:
        """Get accessibility tree (cached for efficiency)."""
        if self._tree_cache and not force_refresh:
            return self._tree_cache

        self._enriched = False
        self.complete = True
        try:
            tree = get_accessibility_tree(self.udid, nested=True, enrich=False, deadline=self.deadline)
        except (SystemExit, OSError) as exc:
            raise TreeReadError from exc
        self._tree_cache = tree if isinstance(tree, dict) else {}
        # Use dimensions from the same snapshot, including after an orientation change.
        frame = self._tree_cache.get("frame") or {}
        self._screen_size = None
        if (frame.get("x") == frame.get("y") == 0 and
                all(isinstance(frame.get(k), (float, int)) and frame[k] > 0 for k in ("width", "height"))):
            self._screen_size = (frame["width"], frame["height"])
        return self._tree_cache

    def enrich(self, tree):
        if not self._enriched:
            try:
                self.complete = fill_empty_bars(tree, self.udid, deadline=self.deadline)
            except OSError as exc:
                raise TreeReadError from exc
            self._enriched = True

    @staticmethod
    def _flatten_tree(tree, stop_at_bar=False):
        for node in walk(tree):
            if stop_at_bar and is_empty_bar(node):
                return
            if node.get("type"):
                yield Element(
                    type=node["type"],
                    label=node.get("AXLabel"),
                    value=None if node.get("AXValue") is None else str(node["AXValue"]),
                    identifier=node.get("AXUniqueId"),
                    frame=node.get("frame") or {},
                    traits=node.get("traits", []),
                    enabled=node.get("enabled", True),
                )

    def list_elements(self, force_refresh: bool = False) -> list[Element]:
        """Get flat list of all UI elements on current screen."""
        tree = self.get_accessibility_tree(force_refresh)
        self.enrich(tree)
        return list(self._flatten_tree(tree))

    def find_element(
        self,
        text: str | None = None,
        element_type: str | None = None,
        identifier: str | None = None,
        index: int = 0,
        fuzzy: bool = True,
        include_disabled: bool = False,
    ) -> Element | None:
        """
        Find element by various criteria.

        Args:
            text: Text to search in label/value
            element_type: Type of element (Button, TextField, etc.)
            identifier: Accessibility identifier
            index: Which matching element to return (0-based)
            fuzzy: Use fuzzy matching for text

        Returns:
            Element if found, None otherwise
        """
        tree = self.get_accessibility_tree()
        # A later bar cannot beat a first, top-ranked whole control match.
        # A bar earlier in tree order, an indexed search or a weaker match
        # requires full discovery to preserve ranking and duplicate labels.
        # An identifier is unique, so a bar before the content cannot hold another match.
        if not self._enriched and index == 0:
            candidate = self.match(self._flatten_tree(tree, stop_at_bar=not identifier), text,
                                   element_type, identifier, index, fuzzy, include_disabled)
            if candidate and (not text or text_rank(candidate, text) == (False, False)):
                return candidate
        self.enrich(tree)
        return self.match(self._flatten_tree(tree), text, element_type, identifier, index,
                          fuzzy, include_disabled)

    @staticmethod
    def match(elements, text, element_type, identifier, index, fuzzy, include_disabled):
        matches = []

        for elem in elements:
            if not include_disabled and not elem.enabled:
                continue

            if element_type and elem.type != element_type:
                continue

            if identifier and elem.identifier != identifier:
                continue

            if text:
                elem_text = (elem.label or "") + " " + (elem.value or "")
                if fuzzy:
                    if text.lower() not in elem_text.lower():
                        continue
                elif text not in (elem.label, elem.value):
                    continue

            matches.append(elem)

        if text:
            matches = rank_text_matches(matches, text)

        if matches and 0 <= index < len(matches):
            return matches[index]

        return None

    def tap(self, element: Element) -> bool:
        """Tap on an element."""
        x, y = element.center
        return self.tap_at(x, y)

    def tap_at(self, x: int, y: int) -> bool:
        """Tap at specific coordinates."""
        cmd = ["idb", "ui", "tap", str(x), str(y)]
        if self.udid:
            cmd.extend(["--udid", self.udid])

        remaining(self.deadline)  # Raises, before anything is sent, once time is up.
        try:
            tapped = idb_client.tap(self.udid, x, y, self.deadline)
            if tapped is not None:
                return tapped
            # Never sent, so this cannot be a second tap.
            subprocess.run(cmd, capture_output=True, check=True, timeout=remaining(self.deadline))
            return True
        except subprocess.TimeoutExpired:
            print("Tap timed out. Inspect the screen before retrying.", file=sys.stderr)
            failure("tap-timeout")
        except subprocess.CalledProcessError:
            return False

    def _warmup_companion(self) -> None:
        """Best-effort read-only companion call to warm the idb connection.

        The first idb call after an idle period pays cold companion-connection
        latency (worse than the ~150-500ms warm floor). Issuing one throwaway
        read before a timed multi-tap sequence keeps that cost off the first
        timed tap. Errors are ignored — this is purely an optimization.
        """
        try:
            if idb_client.describe_points(self.udid, [(1, 1)]) != [None]:
                return
        except Exception:
            pass
        cmd = ["idb", "ui", "describe-point", "1", "1"]
        if self.udid:
            cmd.extend(["--udid", self.udid])
        try:
            subprocess.run(cmd, capture_output=True, check=False)
        except Exception:
            pass

    def multi_tap(
        self, x: int, y: int, count: int, interval_ms: int
    ) -> tuple[bool, list[float]]:
        """Dispatch `count` taps at (x, y) with deterministic in-process timing.

        Timing is driven by a monotonic clock: tap i is scheduled at
        ``t0 + i * interval``. Because the previous tap's ``subprocess.run`` already
        consumed part of the interval, we sleep only the REMAINING time until each
        tap's scheduled moment (clamped to 0 if we're already behind schedule).

        Reuses the single-tap mechanism (``tap_at``); for count=1
        this is one plain tap with no warm-up and no sleep — identical to ``tap_at``.

        Returns (all_dispatched_ok, achieved_intervals_ms) where the second element
        lists the measured gap in milliseconds between consecutive tap dispatches.
        """

        interval = interval_ms / 1000.0
        achieved: list[float] = []

        # Warm the companion once so the first TIMED tap isn't the cold one, which
        # would blow the interval. Only pay this cost for real multi-tap sequences.
        if count > 1:
            self._warmup_companion()

        t0 = time.monotonic()
        last_dispatch = t0
        all_ok = True
        for i in range(count):
            if i > 0:
                # Sleep only the time still owed until this tap's scheduled moment;
                # the prior subprocess already ate part of the interval.
                remaining = (t0 + i * interval) - time.monotonic()
                if remaining > 0:
                    time.sleep(remaining)
            dispatch = time.monotonic()
            if i > 0:
                achieved.append((dispatch - last_dispatch) * 1000.0)
            last_dispatch = dispatch
            if not self.tap_at(x, y):
                all_ok = False
        return (all_ok, achieved)

    def enter_text(self, text: str, element: Element | None = None) -> bool:
        """
        Enter text into element or current focus.

        Args:
            text: Text to enter
            element: Optional element to tap first

        Returns:
            Success status
        """
        if element:
            if not self.tap(element):
                return False
            # Small delay for focus
            time.sleep(0.5)

        cmd = ["idb", "ui", "text", text]
        if self.udid:
            cmd.extend(["--udid", self.udid])

        try:
            subprocess.run(cmd, capture_output=True, check=True)
            return True
        except subprocess.CalledProcessError:
            return False

    def find_and_tap(
        self,
        text: str | None = None,
        element_type: str | None = None,
        identifier: str | None = None,
        index: int = 0,
        force: bool = False,
        count: int = 1,
        interval_ms: int = 100,
        fuzzy: bool = True,
    ) -> tuple[bool, str]:
        """
        Find element and tap it (optionally `count` times, `interval_ms` apart).

        A text search that lands on plain text is refused: the tap would do nothing
        and still report success. Naming the type with element_type taps it anyway.

        Refuses to tap an element whose center is outside the viewport unless
        force=True (an off-screen tap silently hits whatever is at that screen
        position). The viewport check runs ONCE, not per tap. Returns
        (success, message) tuple; for count>1 the message carries the honest
        achieved-interval report (and any warning) on additional lines.
        """
        element = self.find_element(text, element_type, identifier, index, fuzzy)

        if not element:
            criteria = []
            if text:
                criteria.append(f"text='{text}'")
            if element_type:
                criteria.append(f"type={element_type}")
            if identifier:
                criteria.append(f"id={identifier}")
            return (False, f"Not found: {', '.join(criteria)}")

        if element.frame_error:
            return False, f"{element.frame_error}: {element.description}"

        if text and not element_type and element.type in INERT_TYPES:
            return (
                False,
                f"Refusing to tap {element.description}: it is not a control, so the tap "
                f"would do nothing. Pass --find-type {element.type} to tap it anyway.",
            )

        if not force:
            in_viewport, reason = self.viewport_check(element)
            if not in_viewport:
                return (False, reason)

        # Preserve the exact single-tap output for the common case.
        if count == 1:
            if self.tap(element):
                return (True, f"Tapped: {element.description} at {element.center}")
            return (False, f"Failed to tap: {element.description}")

        x, y = element.center
        ok, achieved = self.multi_tap(x, y, count, interval_ms)
        if not ok:
            return (False, f"Failed to tap: {element.description}")
        suffix, warning = format_intervals(achieved, interval_ms)
        message = f"Tapped {count}x: {element.description} at {element.center} — {suffix}"
        if warning:
            message = f"{message}\n{warning}"
        return (True, message)

    def find_and_enter_text(
        self,
        text_to_enter: str,
        find_text: str | None = None,
        element_type: str | None = "TextField",
        identifier: str | None = None,
        index: int = 0,
        fuzzy: bool = True,
    ) -> tuple[bool, str]:
        """
        Find element and enter text into it.

        Returns:
            (success, message) tuple
        """
        element = self.find_element(find_text, element_type, identifier, index, fuzzy)

        if not element:
            return (False, "TextField not found")

        if self.enter_text(text_to_enter, element):
            return (True, f"Entered text in: {element.description}")
        return (False, "Failed to enter text")


def walk(node):
    yield node
    for child in node.get("children") or []:
        if isinstance(child, dict):
            yield from walk(child)


def text_rank(element, text):
    whole = text.lower() in ((element.label or "").lower(), (element.value or "").lower())
    return (element.type not in TAPPABLE_TYPES, not whole)


def rank_text_matches(matches: list[Element], text: str) -> list[Element]:
    """Put controls before plain text, then whole-label matches before substrings.

    A substring search for "Log Set" also matches any plain text that holds those words,
    such as a hint above the button. The sort is stable, so each tier stays in tree
    order.
    """
    return sorted(matches, key=lambda element: text_rank(element, text))


def format_intervals(achieved: list[float], interval_ms: int) -> tuple[str, str | None]:
    """Build the honest multi-tap report pieces.

    Returns (suffix, warning) where `suffix` is e.g. ``intervals: [212ms]`` (all
    achieved intervals rounded to whole ms) and `warning` is an advisory line if
    ANY achieved interval overshot the requested interval by more than 50ms
    (meaning the taps may have missed a debounce window), else None.
    """
    suffix = f"intervals: [{', '.join(f'{round(a)}ms' for a in achieved)}]"
    warning = None
    if any(a > interval_ms + 50 for a in achieved):
        warning = (
            f"Warning: achieved interval(s) exceeded the requested {interval_ms}ms "
            "by >50ms — the taps may have missed the debounce window. Re-run to retry "
            "(a second run is warmer)."
        )
    return suffix, warning


def failure(reason: str) -> None:
    directory = os.environ.get("SIM_ARTIFACT_DIR")
    if directory:
        (Path(directory) / ".reason").write_text(reason)
    sys.exit(1)


def check_snapshot(navigator, selector, gone):
    tree = navigator.get_accessibility_tree(force_refresh=True)
    if not tree.get("children") or not any(n.get("type") for n in walk(tree) if n is not tree):
        return "empty-tree"
    element = navigator.find_element(**selector, include_disabled=True)
    if gone:
        if element:
            return "still-present"
        if not navigator.complete:
            return "incomplete-tree"
        print("Absent from accessibility tree")
        return None
    if element is None:
        return "not-found" if navigator.complete else "incomplete-tree"
    if element.frame_error:
        return element.frame_error
    if not navigator.viewport_check(element)[0]:
        return "off-screen"
    print(f"Visible: {element.description} at {element.center}")
    return None


def verify(navigator, selector, gone, seconds):
    # Zero means one bounded read. Only reads repeat, never the action.
    budget = time.monotonic() + (seconds or 5)
    navigator.deadline = min(navigator.deadline, budget) if navigator.deadline is not None else budget
    delay = 0.15
    reason = "read-timeout"
    while True:
        try:
            remaining(navigator.deadline)
            result = check_snapshot(navigator, selector, gone)
        except TreeReadError:
            result = "tree-error"
        except subprocess.TimeoutExpired:
            break
        if result is None:
            return
        reason = result
        left = navigator.deadline - time.monotonic()
        if not seconds or left <= delay:
            break
        time.sleep(delay)
        delay = min(0.8, delay * 2)
    print(f"Verification failed: {reason}")
    failure(reason)


def main():
    try:
        run()
    except TreeReadError:
        failure("tree-error")
    except subprocess.TimeoutExpired:
        print("Device or target lookup timed out before dispatch.", file=sys.stderr)
        failure("read-timeout")


def run():
    parser = argparse.ArgumentParser(description="Navigate iOS apps using accessibility data")

    parser.add_argument("--find-text", help="Find by substring, ignoring case. Controls rank first, then exact matches")
    parser.add_argument("--find-exact", help="Find by the whole label or value, matching case")
    parser.add_argument("--find-type", help="Element type (Button, TextField, etc.)")
    parser.add_argument("--find-id", help="Accessibility identifier")
    parser.add_argument("--index", type=int, default=0, help="Which match to use (0-based), in ranked order for a text search")

    parser.add_argument("--tap", action="store_true", help="Tap the found element")
    parser.add_argument(
        "--force",
        action="store_true",
        help="Tap even if the element's center is outside the viewport (off-screen)",
    )
    parser.add_argument(
        "--tap-at",
        nargs="+",
        metavar="COORD",
        help='Tap at coordinates: "X,Y" or X Y (e.g. --tap-at 370,94 or --tap-at 370 94)',
    )
    parser.add_argument(
        "--tap-count",
        type=int,
        default=1,
        help="Number of taps to dispatch in-process (default 1, must be >= 1). "
        "Use >1 for deterministic multi-tap (e.g. double-tap debounce testing).",
    )
    parser.add_argument(
        "--interval-ms",
        type=int,
        default=100,
        help="Requested inter-tap interval in ms for --tap-count > 1 (default 100). "
        "The achieved interval is reported honestly and may exceed this due to idb latency.",
    )
    parser.add_argument("--enter-text", help="Enter text into element")

    parser.add_argument(
        "--screenshot-coords",
        action="store_true",
        help="Interpret tap coordinates as from a screenshot (requires --screenshot-width/height)",
    )
    parser.add_argument(
        "--screenshot-width",
        type=int,
        help="Screenshot width for coordinate transformation",
    )
    parser.add_argument(
        "--screenshot-height",
        type=int,
        help="Screenshot height for coordinate transformation",
    )

    parser.add_argument(
        "--udid",
        help="Device UDID (auto-detects booted simulator if not provided)",
    )
    parser.add_argument("--list", action="store_true", help="List all tappable elements")

    checks = parser.add_mutually_exclusive_group()
    checks.add_argument("--assert-visible", action="store_true", help="Check the match center is on screen now")
    checks.add_argument("--wait-for", type=float, metavar="SECONDS", help="Wait for an on-screen match")
    checks.add_argument("--wait-gone", type=float, metavar="SECONDS", help="Wait for absence from the tree")
    expectations = parser.add_mutually_exclusive_group()
    expectations.add_argument("--expect-id", help="After one tap, wait for this ID on screen")
    expectations.add_argument("--expect-gone-id", help="After one tap, wait for this ID to leave the tree")
    parser.add_argument("--wait", type=float, metavar="SECONDS", help="Verification wait within the five-second action budget (0 to 5 seconds)")
    args = parser.parse_args()
    expected = args.expect_id if args.expect_id is not None else args.expect_gone_id
    if expected is not None:
        if (not expected.strip() or args.tap == (args.tap_at is not None) or args.tap_count != 1
                or args.list or args.enter_text is not None):
            parser.error("an expectation requires one tap and a nonempty expected identifier")
        if args.tap and not any((args.find_id, args.find_text, args.find_exact, args.find_type)):
            parser.error("select the control to tap")
        if args.wait is None:
            args.wait = 5
    elif args.wait is not None:
        parser.error("--wait requires --expect-id or --expect-gone-id")
    if any(s is not None and not 0 <= s <= 5 for s in (args.wait_for, args.wait_gone, args.wait)):
        parser.error("wait must be between 0 and 5 seconds")
    checking = args.assert_visible or args.wait_for is not None or args.wait_gone is not None
    if checking:
        if args.tap or args.tap_at or args.enter_text is not None or args.list:
            parser.error("use --expect-id or --expect-gone-id with a tap")
        if not any((args.find_id, args.find_type, args.find_text, args.find_exact)) or args.index < 0:
            parser.error("verification requires a selector and a nonnegative index")

    if args.tap_count < 1:
        print(f"Error: --tap-count must be >= 1 (got {args.tap_count})")
        sys.exit(1)

    # Discovery, target lookup, dispatch and polling share a deadline.
    # Never reset the clock or repeat a tap after a failed read.
    deadline = time.monotonic() + 5 if expected is not None or checking else None
    try:
        udid = resolve_udid(args.udid, deadline=deadline)
    except RuntimeError as e:
        print(f"Error: {e}")
        failure("device-error")

    navigator = Navigator(udid=udid)
    navigator.deadline = deadline

    if checking:
        selector = dict(text=args.find_text or args.find_exact, identifier=args.find_id,
                        element_type=args.find_type, index=args.index, fuzzy=args.find_text is not None)
        return verify(navigator, selector, args.wait_gone is not None, args.wait_gone or args.wait_for or 0)

    if args.list:
        elements = navigator.list_elements()

        tappable = [
            e
            for e in elements
            if e.enabled and e.type in TAPPABLE_TYPES
        ]

        print(f"Tappable elements ({len(tappable)}):")
        for elem in tappable[:10]:  # Limit output for tokens
            print(f"  {elem.type}: \"{elem.label or elem.value or 'Unnamed'}\" {elem.center}")

        if len(tappable) > 10:
            print(f"  ... and {len(tappable) - 10} more")
        sys.exit(0)

    if args.tap_at is not None:
        try:
            x, y = parse_coords(args.tap_at)
        except ValueError as e:
            print(f"Error: {e}")
            sys.exit(1)

        if args.screenshot_coords:
            if not args.screenshot_width or not args.screenshot_height:
                print(
                    "Error: --screenshot-coords requires --screenshot-width and --screenshot-height"
                )
                sys.exit(1)

            src_x, src_y = x, y
            device_w, device_h = navigator.screen_size()
            x, y = transform_screenshot_coords(
                x,
                y,
                args.screenshot_width,
                args.screenshot_height,
                device_w,
                device_h,
            )
            print(
                f"Transformed screenshot coords ({src_x}, {src_y}) "
                f"to device coords ({x}, {y})"
            )

        if args.tap_count == 1:
            if navigator.tap_at(x, y):
                print(f"Tapped at ({x}, {y})")
            else:
                print(f"Failed to tap at ({x}, {y})")
                failure("tap-failed")
        else:
            ok, achieved = navigator.multi_tap(x, y, args.tap_count, args.interval_ms)
            if not ok:
                print(f"Failed to tap at ({x}, {y})")
                failure("tap-failed")
            suffix, warning = format_intervals(achieved, args.interval_ms)
            print(
                f"Tapped {args.tap_count}x at ({x}, {y}) — {suffix} "
                f"(requested {args.interval_ms}ms)"
            )
            if warning:
                print(warning)

    elif args.tap:
        text = args.find_text or args.find_exact
        fuzzy = args.find_text is not None

        success, message = navigator.find_and_tap(
            text=text,
            element_type=args.find_type,
            identifier=args.find_id,
            index=args.index,
            force=args.force,
            count=args.tap_count,
            interval_ms=args.interval_ms,
            fuzzy=fuzzy,
        )

        print(message)
        if not success:
            if message.startswith("Not found:"):
                failure("not-found" if navigator.complete else "incomplete-tree")
            if message.startswith(("off-screen:", "zero-frame:", "missing-frame:")):
                failure(message.split(":", 1)[0])
            if message.startswith("Refusing"):
                failure("not-control")
            failure("tap-failed")

    elif args.enter_text:
        text = args.find_text or args.find_exact
        fuzzy = args.find_text is not None

        success, message = navigator.find_and_enter_text(
            text_to_enter=args.enter_text,
            find_text=text,
            element_type=args.find_type or "TextField",
            identifier=args.find_id,
            index=args.index,
            fuzzy=fuzzy,
        )

        print(message)
        if not success:
            failure("not-found" if message == "TextField not found" else "entry-failed")

    else:
        text = args.find_text or args.find_exact
        fuzzy = args.find_text is not None

        element = navigator.find_element(
            text=text,
            element_type=args.find_type,
            identifier=args.find_id,
            index=args.index,
            fuzzy=fuzzy,
        )

        if element:
            if element.frame_error:
                print(element.frame_error)
                failure(element.frame_error)
            print(f"Found: {element.description} at {element.center}")
        else:
            print("Element not found")
            failure("not-found" if navigator.complete else "incomplete-tree")

    if expected is not None:
        print("Checking the result of the dispatched tap", flush=True)
        verify(navigator, {"identifier": expected}, args.expect_gone_id is not None, args.wait)


if __name__ == "__main__":
    main()
