#!/usr/bin/env python3
"""
Shared IDB utility functions.

This module provides common IDB operations used across multiple scripts.
Follows Jackson's Law - only shared code that's truly reused, not speculative.
"""

from __future__ import annotations

import json
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

from . import idb_client


def remaining(deadline):
    if deadline is None:
        return None
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        raise subprocess.TimeoutExpired("idb", 0)
    return seconds


def get_accessibility_tree(udid: str | None = None, nested: bool = True, *,
                           enrich: bool = True, deadline: float | None = None) -> dict:
    """
    Fetch accessibility tree from IDB.

    The accessibility tree represents the complete UI hierarchy of the current
    screen, with all element properties needed for semantic navigation.

    Args:
        udid: Device UDID (uses booted simulator if None)
        nested: Include nested structure (default True). If False, returns flat array.

    Returns:
        Root element of accessibility tree as dict.
        Structure: {
            "type": "Window",
            "AXLabel": "App Name",
            "frame": {"x": 0, "y": 0, "width": 390, "height": 844},
            "children": [...]
        }

    Raises:
        SystemExit: If IDB command fails or returns invalid JSON

    Example:
        tree = get_accessibility_tree("UDID123")
        # Root is Window element with all children nested
    """
    cmd = ["idb", "ui", "describe-all", "--json"]
    if nested:
        cmd.append("--nested")
    if udid:
        cmd.extend(["--udid", udid])

    try:
        output = idb_client.describe_all(udid, nested, deadline)
        if output is None:
            output = subprocess.run(cmd, capture_output=True, text=True, check=True,
                                    timeout=remaining(deadline)).stdout
        tree_data = json.loads(output)

        # IDB returns array format, extract first element (root)
        if isinstance(tree_data, list) and len(tree_data) > 0:
            tree_data = tree_data[0]
        if nested and enrich and isinstance(tree_data, dict):
            fill_empty_bars(tree_data, udid, deadline=deadline)
        return tree_data
    except subprocess.CalledProcessError as e:
        print(f"Error: Failed to get accessibility tree: {e.stderr}", file=sys.stderr)
        sys.exit(1)
    except json.JSONDecodeError:
        print("Error: Invalid JSON from idb", file=sys.stderr)
        sys.exit(1)


# How far apart the bar probes are, in points. Half the narrowest tab seen on the shared device
# (94pt), and no wider than the narrowest navigation bar button (Today's Settings, 36pt),
# so every button gets at least one probe.
BAR_PROBE_STEP = 36

# How `describe-all` describes the navigation bar's container. Its identifier is no guide:
# it is the screen's title when it has one ("Today"), and a SwiftUI class name if not.
NAV_BAR_ROLE = "Nav bar"


def is_empty_bar(node: dict) -> bool:
    """
    True for a bar that `describe-all` reports with no children although its buttons
    exist: the system tab bar, or a navigation bar whose trailing buttons
    iOS 26 draws as one glass group.
    """
    if node.get("type") != "Group" or node.get("children"):
        return False
    return node.get("AXLabel") == "Tab Bar" or node.get("role_description") == NAV_BAR_ROLE


def fill_empty_bars(root: dict, udid: str | None = None, *, deadline: float | None = None) -> bool:
    """
    Add the bar buttons that `describe-all` leaves out.
    Return False if any probe failed, so absence cannot be inferred from partial data.

    On iOS 26, `idb ui describe-all` reports two bars as one childless `Group`:

    - The tab bar, labeled "Tab Bar".
    - The navigation bar, when it has two trailing buttons in one glass group, such as
      a note button and a history button, or when the screen's title is in the bar. The group has the role description "Nav bar", and
      Back drops out with the rest.

    The buttons are still in the accessibility tree: `idb ui describe-point` inside the
    bar returns each one, a tab as a `RadioButton` with its label ("Today", "History")
    and `AXValue` 1 when selected, a navigation button as a `Button` with its label and
    identifier (`BackButton`, `note-button`, `past-sets`). So this probes a row of
    points across empty bars with bounded concurrency (over idb_client's one connection,
    else with a command for each) and adds each distinct element found as a child. Every
    script that reads the tree through `get_accessibility_tree` then sees the buttons,
    and can tap them by label or id.
    """
    bars: list[dict] = []

    def collect(node: dict) -> None:
        for child in node.get("children") or []:
            if isinstance(child, dict):
                collect(child)
        if is_empty_bar(node):
            bars.append(node)

    collect(root)

    probes = []
    complete = True
    for bar in bars:
        frame = bar.get("frame") or {}
        x, y = frame.get("x", 0), frame.get("y", 0)
        width, height = frame.get("width", 0), frame.get("height", 0)
        if width <= 0 or height <= 0:
            complete = False
            continue
        # The tab buttons sit in the upper part of the bar; the rest is the home
        # indicator. The navigation buttons sit across the same band.
        probe_y = int(y + height * 0.4)
        for probe_x in range(int(x + BAR_PROBE_STEP / 2), int(x + width), BAR_PROBE_STEP):
            probes.append((bar, probe_x, probe_y))

    if not probes:
        return complete

    outputs = idb_client.describe_points(udid, [(x, y) for _, x, y in probes], deadline)

    def probe(item, output):
        bar, x, y = item
        try:
            if output is None:
                cmd = ["idb", "ui", "describe-point", str(x), str(y)]
                if udid:
                    cmd.extend(["--udid", udid])
                output = subprocess.run(cmd, capture_output=True, text=True, check=True,
                                        timeout=remaining(deadline)).stdout
            return bar, json.loads(output), True
        except (subprocess.CalledProcessError, json.JSONDecodeError):
            return bar, None, False

    found: dict[int, dict[tuple, dict]] = {id(bar): {} for bar in bars}
    with ThreadPoolExecutor(max_workers=12) as pool:
        results = list(pool.map(probe, probes, outputs))
    for bar, element, ok in results:
        complete &= ok
        if not isinstance(element, dict):
            complete = False
            continue
        if is_empty_bar(element):
            continue
        # idb 1.6 returns the frame keys in a different order on each call, so the key
        # sorts them. `str(frame)` counted one tab as two.
        frame_key = tuple(sorted((element.get("frame") or {}).items()))
        found[id(bar)].setdefault(frame_key, element)

    for bar in bars:
        bar["children"] = sorted(
            found[id(bar)].values(), key=lambda e: (e.get("frame") or {}).get("x", 0)
        )
    return complete


def flatten_tree(node: dict, depth: int = 0, elements: list[dict] | None = None) -> list[dict]:
    """
    Flatten nested accessibility tree into list of elements.

    Converts the hierarchical accessibility tree into a flat list where each
    element includes its depth for context.

    Args:
        node: Root node of tree (typically from get_accessibility_tree)
        depth: Current depth (used internally, start at 0)
        elements: Accumulator list (used internally, start as None)

    Returns:
        Flat list of elements, each with "depth" key indicating nesting level.
        Structure of each element: {
            "type": "Button",
            "AXLabel": "Login",
            "frame": {...},
            "depth": 2,
            ...
        }

    Example:
        tree = get_accessibility_tree()
        flat = flatten_tree(tree)
        for elem in flat:
            print(f"{'  ' * elem['depth']}{elem.get('type')}: {elem.get('AXLabel')}")
    """
    if elements is None:
        elements = []

    node_copy = node.copy()
    node_copy["depth"] = depth
    elements.append(node_copy)

    for child in node.get("children", []):
        flatten_tree(child, depth + 1, elements)

    return elements


def count_elements(node: dict) -> int:
    """
    Count total elements in tree (recursive).

    Traverses entire tree counting all elements for reporting purposes.

    Args:
        node: Root node of tree

    Returns:
        Total element count including root and all descendants

    Example:
        tree = get_accessibility_tree()
        total = count_elements(tree)
        print(f"Screen has {total} elements")
    """
    count = 1
    for child in node.get("children", []):
        count += count_elements(child)
    return count


def get_screen_size(udid: str | None = None) -> tuple[int, int]:
    """
    Get screen dimensions from accessibility tree.

    Extracts the screen size from the root element's frame. Useful for
    gesture calculations and coordinate normalization.

    Args:
        udid: Device UDID (uses booted if None)

    Returns:
        (width, height) tuple. Defaults to (390, 844) if detection fails
        or tree cannot be accessed.

    Example:
        width, height = get_screen_size()
        center_x = width // 2
        center_y = height // 2
    """
    DEFAULT_WIDTH = 390  # iPhone 14
    DEFAULT_HEIGHT = 844

    try:
        tree = get_accessibility_tree(udid, nested=False)
        frame = tree.get("frame", {})
        width = int(frame.get("width", DEFAULT_WIDTH))
        height = int(frame.get("height", DEFAULT_HEIGHT))
        return (width, height)
    except Exception:
        return (DEFAULT_WIDTH, DEFAULT_HEIGHT)
