"""Reads one screen of the emulator, as host.sh's dump prints it, from stdin.

ui.py list [--all]                     the elements, with positions in dp
ui.py tap <label> | --id TAG  [--index N] [--force]
                                       "<x> <y> <what>", the point in pixels
"""

import argparse
import re
import sys
import xml.etree.ElementTree as ET


class Screen:
    def __init__(self, text):
        head, _, rest = text.partition("<?xml")
        # An override line, when there is one, comes after the physical one and wins.
        self.width, self.height = map(int, re.findall(r"size: (\d+)x(\d+)", head)[-1])
        self.scale = int(re.findall(r"density: (\d+)", head)[-1]) / 160
        self.keyboard = "mInputShown=true" in head
        xml = "<?xml" + rest[: rest.rindex("</hierarchy>") + len("</hierarchy>")]
        root = ET.fromstring(xml.encode())
        # `wm size` gives the portrait size whichever way the screen is turned.
        if root.get("rotation") in ("1", "3"):
            self.width, self.height = self.height, self.width
        self.elements = []
        self.packages = []
        self._walk(root, None)

    def _walk(self, node, target):
        """target is the nearest clickable element around this one, itself included."""
        for child in node:
            element = Element(child, self)
            if element.package and element.package not in self.packages:
                self.packages.append(element.package)
            inner = element if element.clickable else target
            element.target = inner
            if element.visible:
                self.elements.append(element)
            self._walk(child, inner)


class Element:
    def __init__(self, node, screen):
        get = node.get
        left, top, right, bottom = map(int, re.findall(r"-?\d+", get("bounds")))
        self.box = (left, top, right, bottom)
        self.center = ((left + right) // 2, (top + bottom) // 2)
        self.visible = right > left and bottom > top and left < screen.width and top < screen.height
        self.text = get("text") or ""
        self.description = get("content-desc") or ""
        self.label = self.text or self.description
        self.id = (get("resource-id") or "").rpartition("/")[2]
        self.package = get("package")
        self.kind = get("class", "").rpartition(".")[2]
        self.clickable = get("clickable") == "true" or self.kind == "EditText"
        self.states = [s for s in ("selected", "checked", "focused") if get(s) == "true"]
        if get("enabled") == "false":
            self.states.append("disabled")
        self.scale = screen.scale
        # A Compose tab or row has no label of its own, only the text inside it.
        inside = [t.get("text") or t.get("content-desc") for t in node.iter()]
        self.inside = " / ".join(filter(None, inside)) if self.clickable or self.states else ""

    def describe(self):
        left, top, right, bottom = (round(v / self.scale) for v in self.box)
        parts = [f"{left},{top} {right - left}x{bottom - top}".ljust(16), self.kind]
        if self.label:
            parts.append(f'"{self.label}"')
        elif self.inside:
            parts.append(f"({self.inside[:80]})")
        if self.id:
            parts.append(f"#{self.id}")
        if self.clickable:
            parts.append("tap")
        return " ".join(parts + self.states)


def find(screen, label, tag):
    """The matches: whole labels before parts of one, each in screen order."""
    if tag:
        return [e for e in screen.elements if e.id == tag]
    want = label.casefold()

    def labels(e):
        return [t.casefold() for t in (e.text, e.description) if t]

    whole = [e for e in screen.elements if want in labels(e)]
    return whole or [e for e in screen.elements if any(want in t for t in labels(e))]


def tappable(screen, limit=25):
    """What a missed tap could have meant, so the caller need not read the screen again."""
    shown = [e.describe() for e in screen.elements if e.clickable and (e.inside or e.id)]
    more = [f"  and {len(shown) - limit} more"] if len(shown) > limit else []
    head = f"{', '.join(screen.packages)}{', keyboard up' if screen.keyboard else ''}, to tap:"
    return "\n".join([head, *(f"  {line}" for line in shown[:limit]), *more])


def tap_point(screen, args):
    name = f"#{args.id}" if args.id else f'"{args.label}"'
    found = find(screen, args.label, args.id)
    if not found:
        sys.exit(f"ERROR: {name} is not on screen. Scroll, or run: emu ui\n{tappable(screen)}")
    live = [e for e in found if e.target] if not args.force else found
    if not live:
        sys.exit(f"ERROR: {name} is plain text, so a tap does nothing. --force taps it anyway.")
    # A button and the text in it are one target.
    unique = {id(e.target or e): e for e in reversed(live)}
    live = [e for e in live if unique[id(e.target or e)] is e]
    if len(live) > 1 and args.index is None:
        lines = "\n".join(f"  --index {i}: {e.describe()}" for i, e in enumerate(live))
        sys.exit(f"ERROR: {name} matches {len(live)} elements. Pick one:\n{lines}")
    if (args.index or 0) >= len(live):
        sys.exit(f"ERROR: {name} has only {len(live)} matches")
    element = live[args.index or 0]
    if "disabled" in (element.target or element).states and not args.force:
        sys.exit(f"ERROR: {name} is disabled. --force taps it anyway.")
    return *element.center, f"Tapped {element.describe()}"


def main():
    parser = argparse.ArgumentParser(prog="emu")
    commands = parser.add_subparsers(dest="command", required=True)
    listing = commands.add_parser("list")
    listing.add_argument("--all", action="store_true", help="unlabeled elements too")
    tap = commands.add_parser("tap")
    tap.add_argument("label", nargs="?")
    tap.add_argument("--id")
    tap.add_argument("--index", type=int)
    tap.add_argument("--force", action="store_true")
    args = parser.parse_args()
    if args.command == "tap" and bool(args.label) == bool(args.id):
        parser.error("tap needs one of: a label, --id TAG, --at X,Y")

    screen = Screen(sys.stdin.read())
    if args.command == "tap":
        print(*tap_point(screen, args))
        return
    size = f"{screen.width / screen.scale:.0f}x{screen.height / screen.scale:.0f} dp"
    keyboard = ", keyboard up" if screen.keyboard else ""
    print(f"{', '.join(screen.packages)}, {size}{keyboard}")
    for element in screen.elements:
        if args.all or element.label or element.id or element.clickable or element.states:
            print(element.describe())


if __name__ == "__main__":
    main()
