#!/usr/bin/env python3
"""
iOS Layout Probe — capture element frames and diff them across states.

Detects layout shifts: capture a baseline, perform an action (tap, type,
toggle), capture again, and the diff reports exactly which elements moved,
resized, appeared, or disappeared — and by how many pixels. This is the
automated form of the manual `idb ui describe-all | diff y-positions` workflow.

Why this exists: screen_mapper.py answers "what's on screen"; this answers
"did anything shift when I did X". A control that slides under your thumb as
the UI fills in (a conditionally-rendered line pushing a button down) is a
real UX bug that screenshots make you eyeball — this measures it.

Elements are matched across captures by AXLabel. Same-label duplicates are
paired in top-to-bottom (y) order, so e.g. two "Reps" fields still align.
A non-zero exit code signals at least one shift over the threshold, so this
doubles as an assertion in scripted checks.

Usage:
    # 1. Snapshot the baseline
    python scripts/layout_probe.py capture -o /tmp/before.json

    # 2. Do something (via navigator.py / keyboard.py / gesture.py), then:
    python scripts/layout_probe.py capture -o /tmp/after.json
    python scripts/layout_probe.py diff /tmp/before.json /tmp/after.json

    # Or diff the baseline straight against the current live screen:
    python scripts/layout_probe.py capture -o /tmp/before.json
    #   ...perform action...
    python scripts/layout_probe.py diff /tmp/before.json --live

Options:
    --threshold N   Pixel delta below which movement is ignored (default 1.0)
    --all           In diff, also list elements that did NOT move
    --include-unlabeled
                    Capture interactive elements with no AXLabel too (off by
                    default; unlabeled elements can't be matched reliably)
"""

from __future__ import annotations

import argparse
import json
import sys

from common import flatten_tree, get_accessibility_tree, resolve_udid

# Element types worth tracking for layout. Interactive controls plus the static
# text that commonly drives shifts (a line that appears/disappears).
TRACKED_TYPES = {
    "Button",
    "RadioButton",
    "Link",
    "TextField",
    "SecureTextField",
    "Cell",
    "Switch",
    "Slider",
    "StaticText",
    "Text",
    "Image",
}


def capture(udid: str | None, include_unlabeled: bool = False) -> list[dict]:
    """Snapshot tracked elements with their frames from the live screen."""
    tree = get_accessibility_tree(udid, nested=True)
    elements = []
    for node in flatten_tree(tree):
        elem_type = node.get("type")
        if elem_type not in TRACKED_TYPES:
            continue
        label = (node.get("AXLabel") or node.get("AXValue") or "").strip()
        if not label and not include_unlabeled:
            continue
        frame = node.get("frame") or {}
        if not frame:
            continue
        elements.append(
            {
                "label": label or "<unlabeled>",
                "type": elem_type,
                "x": round(float(frame.get("x", 0)), 1),
                "y": round(float(frame.get("y", 0)), 1),
                "w": round(float(frame.get("width", 0)), 1),
                "h": round(float(frame.get("height", 0)), 1),
            }
        )
    # Stable order: top-to-bottom, then left-to-right.
    elements.sort(key=lambda e: (e["y"], e["x"]))
    return elements


def _key(elem: dict) -> tuple[str, str]:
    return (elem["label"], elem["type"])


def _pair_by_label(before: list[dict], after: list[dict]):
    """Pair elements across captures by (label, type), duplicates in y-order.

    Returns (matched_pairs, only_before, only_after).
    """
    from collections import defaultdict

    b_groups: dict[tuple[str, str], list[dict]] = defaultdict(list)
    a_groups: dict[tuple[str, str], list[dict]] = defaultdict(list)
    for e in before:
        b_groups[_key(e)].append(e)
    for e in after:
        a_groups[_key(e)].append(e)

    matched, only_before, only_after = [], [], []
    for key in set(b_groups) | set(a_groups):
        bs = sorted(b_groups.get(key, []), key=lambda e: (e["y"], e["x"]))
        as_ = sorted(a_groups.get(key, []), key=lambda e: (e["y"], e["x"]))
        for i in range(max(len(bs), len(as_))):
            b = bs[i] if i < len(bs) else None
            a = as_[i] if i < len(as_) else None
            if b and a:
                matched.append((b, a))
            elif b:
                only_before.append(b)
            else:
                only_after.append(a)
    return matched, only_before, only_after


def diff(before: list[dict], after: list[dict], threshold: float, show_all: bool) -> bool:
    """Print a layout diff. Returns True if any shift exceeded the threshold."""
    matched, only_before, only_after = _pair_by_label(before, after)

    shifted = []
    for b, a in matched:
        dx = a["x"] - b["x"]
        dy = a["y"] - b["y"]
        dw = a["w"] - b["w"]
        dh = a["h"] - b["h"]
        moved = abs(dx) > threshold or abs(dy) > threshold
        resized = abs(dw) > threshold or abs(dh) > threshold
        if moved or resized:
            shifted.append((a, dx, dy, dw, dh, moved, resized))

    any_shift = bool(shifted)

    # Appearances/disappearances are sorted by y so the likely shift *source*
    # (the element that came/went) reads in screen order.
    only_before.sort(key=lambda e: e["y"])
    only_after.sort(key=lambda e: e["y"])

    if not shifted and not only_before and not only_after:
        print(f"✓ No layout shift. {len(matched)} elements held position (threshold {threshold}px).")
        if show_all:
            _print_held(matched)
        return False

    if shifted:
        print(f"⚠ {len(shifted)} element(s) SHIFTED (threshold {threshold}px):")
        for a, dx, dy, dw, dh, moved, resized in sorted(shifted, key=lambda t: t[0]["y"]):
            parts = []
            if moved:
                parts.append(f"Δy={dy:+.1f} Δx={dx:+.1f}")
            if resized:
                parts.append(f"Δh={dh:+.1f} Δw={dw:+.1f}")
            print(f"    y={a['y']:>6.1f}  {a['type']:<11} {a['label'][:34]:<34}  {'  '.join(parts)}")

    if only_after:
        print(f"\n+ {len(only_after)} APPEARED (often the shift source):")
        for e in only_after:
            print(f"    y={e['y']:>6.1f}  {e['type']:<11} {e['label'][:42]}")

    if only_before:
        print(f"\n- {len(only_before)} DISAPPEARED:")
        for e in only_before:
            print(f"    y={e['y']:>6.1f}  {e['type']:<11} {e['label'][:42]}")

    if show_all:
        shifted_ids = {id(s[0]) for s in shifted}
        held = [(b, a) for (b, a) in matched if id(a) not in shifted_ids]
        _print_held(held)

    return any_shift


def _print_held(matched):
    held = [a for b, a in matched]
    if held:
        print(f"\n  {len(held)} held position:")
        for e in sorted(held, key=lambda e: e["y"]):
            print(f"    y={e['y']:>6.1f}  {e['type']:<11} {e['label'][:42]}")


def _load(path: str) -> list[dict]:
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, json.JSONDecodeError) as e:
        print(f"Error: could not read snapshot {path}: {e}", file=sys.stderr)
        sys.exit(1)


def main():
    parser = argparse.ArgumentParser(
        description="Capture element frames and diff them across states to find layout shifts."
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_cap = sub.add_parser("capture", help="Snapshot tracked element frames")
    p_cap.add_argument("-o", "--output", help="Write snapshot JSON to this file (else stdout)")
    p_cap.add_argument("--udid", help="Device UDID (auto-detects booted simulator)")
    p_cap.add_argument(
        "--include-unlabeled", action="store_true", help="Also capture elements with no label"
    )

    p_diff = sub.add_parser("diff", help="Compare two snapshots (or a snapshot vs live)")
    p_diff.add_argument("before", help="Baseline snapshot JSON")
    p_diff.add_argument("after", nargs="?", help="Second snapshot JSON (omit with --live)")
    p_diff.add_argument(
        "--live", action="store_true", help="Use the current live screen as the 'after' state"
    )
    p_diff.add_argument(
        "--threshold", type=float, default=1.0, help="Px delta below which movement is ignored"
    )
    p_diff.add_argument("--all", action="store_true", help="Also list elements that did not move")
    p_diff.add_argument("--udid", help="Device UDID (for --live capture)")
    p_diff.add_argument(
        "--include-unlabeled", action="store_true", help="Also capture elements with no label"
    )

    args = parser.parse_args()

    if args.command == "capture":
        try:
            udid = resolve_udid(args.udid)
        except RuntimeError as e:
            print(f"Error: {e}", file=sys.stderr)
            sys.exit(1)
        elements = capture(udid, include_unlabeled=args.include_unlabeled)
        payload = json.dumps(elements, indent=2)
        if args.output:
            with open(args.output, "w") as f:
                f.write(payload)
            print(f"Captured {len(elements)} elements → {args.output}")
        else:
            print(payload)
        return

    # diff
    before = _load(args.before)
    if args.live:
        try:
            udid = resolve_udid(args.udid)
        except RuntimeError as e:
            print(f"Error: {e}", file=sys.stderr)
            sys.exit(1)
        after = capture(udid, include_unlabeled=args.include_unlabeled)
    elif args.after:
        after = _load(args.after)
    else:
        print("Error: provide a second snapshot, or pass --live", file=sys.stderr)
        sys.exit(2)

    any_shift = diff(before, after, threshold=args.threshold, show_all=args.all)
    sys.exit(1 if any_shift else 0)


if __name__ == "__main__":
    main()
