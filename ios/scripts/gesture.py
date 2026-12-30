#!/usr/bin/env python3
"""
iOS Gesture Controller - Swipes and Complex Gestures

Performs navigation gestures like swipes, scrolls, and long presses.
Token-efficient output for common navigation patterns.

This script handles touch gestures for iOS simulator automation. It provides
directional swipes, multi-swipe scrolling, pull-to-refresh, and long presses.
Automatically detects screen size from the device for accurate gesture positioning.

Key Features:
- Directional swipes (up, down, left, right)
- Multi-swipe scrolling with customizable amount
- Pull-to-refresh gesture
- Long press
- Custom swipe between any two points
- Auto-detects screen dimensions from device

NOT supported — pinch: nothing here needed it yet. idb 1.7.7 has `ui pinch`.

NOT supported — press-and-hold-then-drag:
    idb delivers `ui swipe` as a single motion stream with no dwell at the origin, so
    `onLongPress` never fires and the gesture registers as a scroll. Verified across
    pacings from 50ms/step to 322ms/step (well past a 150ms delayLongPress threshold);
    slowing it down does not help. A `drag_and_drop()` helper used to live here that
    was just `swipe_between(..., duration=1.0)` — it was unreachable from the CLI and
    encoded exactly this false assumption, so it was removed rather than left to read
    as an available capability. Long-press-to-reorder must be driven by hand.

Usage Examples:
    # Simple directional swipe
    python scripts/gesture.py --swipe up --udid <device-id>

    # Scroll down multiple times: show what is below
    python scripts/gesture.py --scroll down --scroll-amount 3 --udid <device-id>

    # Pull to refresh
    python scripts/gesture.py --refresh --udid <device-id>

    # Custom swipe coordinates
    python scripts/gesture.py --swipe-from 100,500 --swipe-to 100,100 --udid <device-id>

    # Long press at coordinates
    python scripts/gesture.py --long-press 200,300 --duration 2.0 --udid <device-id>

Output Format:
    Swiped up
    Scrolled down (3x)
    Performed pull to refresh

Directions:
- --swipe names the way the finger moves: --swipe up moves the content up.
- --scroll names the way the view moves through the content, as with a mouse wheel:
  --scroll down shows what is below (the finger swipes up), --scroll up what is above.

Gesture Details:
- Swipes travel 70% of the screen by default, centred on it
- Scrolls are multiple small swipes of 30% each, centred, with delays
- Neither starts at a screen edge, where the system's own gestures live
- Screen size auto-detected from accessibility tree root element
- Falls back to iPhone 14 dimensions (390x844) if detection fails

Technical Details:
- Uses `idb ui swipe x1 y1 x2 y2` and `idb ui tap x y --duration s`
- Durations are in seconds
- Reads the screen size once, and only for a gesture that needs it (not for a swipe
  between two points or a long press, unless --screenshot-coords is set)
- Parses IDB accessibility tree to get root frame dimensions
- All coordinates calculated as fractions of screen size for device independence
"""

from __future__ import annotations

import argparse
import subprocess
import sys
import time
from functools import cached_property

from common import (
    get_screen_size,
    parse_coords,
    resolve_udid,
    transform_screenshot_coords,
)


class GestureController:
    """Performs gestures on iOS simulator."""

    DEFAULT_WIDTH = 390  # iPhone 14
    DEFAULT_HEIGHT = 844

    # Each scroll swipe is slow, so the list moves about as far as the finger. At 0.3 s
    # momentum carried a list two thirds of a screen for 0.3 of travel.
    SCROLL_SECONDS = 1.0

    def __init__(self, udid: str | None = None):
        """Initialize gesture controller."""
        self.udid = udid

    @cached_property
    def screen_size(self) -> tuple[int, int]:
        """Screen size from the device, read on first use: the read takes 300 to 400 ms."""
        return get_screen_size(self.udid)

    def swipe(
        self, direction: str, distance_ratio: float = 0.7, duration: float = 0.3
    ) -> bool:
        """
        Swipe the finger in a direction, centred on the screen.

        Args:
            direction: up, down, left, right: the way the finger moves. A finger that
                moves up moves the content up, so it shows what is below.
            distance_ratio: the finger's travel, as a share of the screen's height (up,
                down) or width (left, right), above 0 and below 1. 0.7 runs from 0.85 to
                0.15 of the screen; 0.3 from 0.65 to 0.35.
            duration: Swipe duration in seconds. A slower swipe leaves less momentum.

        Returns:
            Success status
        """
        if not 0 < distance_ratio < 1:
            raise ValueError(f"distance_ratio must be above 0 and below 1, not {distance_ratio}")
        width, height = self.screen_size
        center_x = width // 2
        center_y = height // 2
        half_y = int(height * distance_ratio / 2)
        half_x = int(width * distance_ratio / 2)

        # Start and end the same distance either side of the centre, so every ratio
        # travels that far, and a zero-length swipe (which idb delivers as a tap)
        # cannot happen.
        if direction == "up":
            start, end = (center_x, center_y + half_y), (center_x, center_y - half_y)
        elif direction == "down":
            start, end = (center_x, center_y - half_y), (center_x, center_y + half_y)
        elif direction == "left":
            start, end = (center_x + half_x, center_y), (center_x - half_x, center_y)
        elif direction == "right":
            start, end = (center_x - half_x, center_y), (center_x + half_x, center_y)
        else:
            return False
        if start == end:
            raise ValueError(f"distance_ratio {distance_ratio} is under one point on this screen")

        return self.swipe_between(start, end, duration)

    def swipe_between(
        self, start: tuple[int, int], end: tuple[int, int], duration: float = 0.3
    ) -> bool:
        """
        Swipe between two points.

        Args:
            start: Starting coordinates (x, y)
            end: Ending coordinates (x, y)
            duration: Swipe duration in seconds

        Returns:
            Success status
        """
        cmd = ["idb", "ui", "swipe"]
        cmd.extend([str(start[0]), str(start[1]), str(end[0]), str(end[1])])

        # Always pass the duration, in seconds. idb 1.6 moves no list for a swipe
        # without one (checked on History, iOS 26.5, 2026-09-27).
        cmd.extend(["--duration", str(duration)])

        if self.udid:
            cmd.extend(["--udid", self.udid])

        try:
            subprocess.run(cmd, capture_output=True, check=True)
            return True
        except subprocess.CalledProcessError:
            return False

    def scroll(self, direction: str, amount: int = 3) -> bool:
        """
        Scroll the content with a few short swipes.

        Args:
            direction: the way the view moves through the content, as with a mouse
                wheel. down shows what is below (the finger swipes up); up shows what
                is above (the finger swipes down).
            amount: Number of short swipes, each 0.3 of the screen's height

        Returns:
            Success status
        """
        finger = {"down": "up", "up": "down"}[direction]
        for _ in range(amount):
            if not self.swipe(finger, distance_ratio=0.3, duration=self.SCROLL_SECONDS):
                return False
            time.sleep(0.2)
        return True

    def tap_and_hold(self, x: int, y: int, duration: float = 2.0) -> bool:
        """
        Long press at coordinates.

        Args:
            x, y: Coordinates
            duration: Hold duration in seconds

        Returns:
            Success status
        """
        cmd = ["idb", "ui", "tap", str(x), str(y), "--duration", str(duration)]

        if self.udid:
            cmd.extend(["--udid", self.udid])

        try:
            subprocess.run(cmd, capture_output=True, check=True)
            return True
        except subprocess.CalledProcessError:
            return False

    def refresh(self) -> bool:
        """Pull to refresh gesture."""
        width, _ = self.screen_size
        start = (width // 2, 100)
        end = (width // 2, 400)
        return self.swipe_between(start, end)


def main():
    """Main entry point."""
    parser = argparse.ArgumentParser(description="Perform gestures on iOS simulator")

    parser.add_argument(
        "--swipe",
        choices=["up", "down", "left", "right"],
        help="Swipe the finger this way, 70%% of the screen (up moves the content up)",
    )
    parser.add_argument(
        "--swipe-from",
        nargs="+",
        metavar="COORD",
        help='Custom swipe start coordinates: "X,Y" or X Y (e.g. 100,500 or 100 500)',
    )
    parser.add_argument(
        "--swipe-to",
        nargs="+",
        metavar="COORD",
        help='Custom swipe end coordinates: "X,Y" or X Y (e.g. 100,100 or 100 100)',
    )
    parser.add_argument(
        "--scroll",
        choices=["up", "down"],
        help="Scroll the content: down shows what is below, up what is above (short swipes)",
    )
    parser.add_argument(
        "--scroll-amount", type=int, default=3, help="Number of scroll swipes (default: 3)"
    )
    parser.add_argument(
        "--long-press",
        nargs="+",
        metavar="COORD",
        help='Long press at coordinates: "X,Y" or X Y (e.g. 200,300 or 200 300)',
    )
    parser.add_argument(
        "--duration", type=float, default=2.0, help="Duration for long press in seconds"
    )
    parser.add_argument("--refresh", action="store_true", help="Pull to refresh gesture")

    parser.add_argument(
        "--screenshot-coords",
        action="store_true",
        help="Interpret swipe coordinates as from a screenshot (requires --screenshot-width/height)",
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

    args = parser.parse_args()

    try:
        udid = resolve_udid(args.udid)
    except RuntimeError as e:
        print(f"Error: {e}")
        sys.exit(1)

    controller = GestureController(udid=udid)

    if args.swipe:
        if controller.swipe(args.swipe):
            print(f"Swiped {args.swipe}")
        else:
            print(f"Failed to swipe {args.swipe}")
            sys.exit(1)

    elif args.swipe_from and args.swipe_to:
        try:
            start = parse_coords(args.swipe_from)
            end = parse_coords(args.swipe_to)
        except ValueError as e:
            print(f"Error: {e}")
            sys.exit(1)

        if args.screenshot_coords:
            if not args.screenshot_width or not args.screenshot_height:
                print(
                    "Error: --screenshot-coords requires --screenshot-width and --screenshot-height"
                )
                sys.exit(1)

            device_w, device_h = controller.screen_size
            start = transform_screenshot_coords(
                start[0],
                start[1],
                args.screenshot_width,
                args.screenshot_height,
                device_w,
                device_h,
            )
            end = transform_screenshot_coords(
                end[0],
                end[1],
                args.screenshot_width,
                args.screenshot_height,
                device_w,
                device_h,
            )
            print("Transformed screenshot coords to device coords")

        if controller.swipe_between(start, end):
            print(f"Swiped from {start} to {end}")
        else:
            print("Failed to swipe")
            sys.exit(1)

    elif args.scroll:
        if controller.scroll(args.scroll, args.scroll_amount):
            print(f"Scrolled {args.scroll} ({args.scroll_amount}x)")
        else:
            print(f"Failed to scroll {args.scroll}")
            sys.exit(1)

    elif args.long_press:
        try:
            coords = parse_coords(args.long_press)
        except ValueError as e:
            print(f"Error: {e}")
            sys.exit(1)
        if controller.tap_and_hold(coords[0], coords[1], args.duration):
            print(f"Long pressed at {coords} for {args.duration}s")
        else:
            print("Failed to long press")
            sys.exit(1)

    elif args.refresh:
        if controller.refresh():
            print("Performed pull to refresh")
        else:
            print("Failed to refresh")
            sys.exit(1)

    else:
        print("Available gestures:")
        print("  --swipe up|down|left|right   Swipe the finger that way (up moves content up)")
        print("  --swipe-from X,Y --swipe-to X,Y  Custom swipe between points")
        print("  --scroll up|down             Scroll: down shows what is below, up what is above")
        print("  --long-press X,Y             Long press at coordinates")
        print("  --refresh                    Pull to refresh")
        print("\nUse --help for full options.")
        sys.exit(0)


if __name__ == "__main__":
    main()
