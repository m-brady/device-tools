#!/usr/bin/env python3
"""
Region Crop - Zoom in on a horizontal band of the screen, addressed in logical points.

Some checks are invisible to both the accessibility tree and a downscaled screenshot:
a doubled hairline, a 2pt spacing asymmetry, a baseline that sits low inside its box.
Unlabelled `pointerEvents="none"` separator Views never reach the a11y tree at all, and
a `half`/`quarter` screenshot averages them away. What those need is a tight, full-
resolution crop of one band.

Doing that by hand means `sips --cropOffset Y X -c H W`, which is y-before-x AND
height-before-width — easy to transpose, and a transposed crop looks like a legitimate
result rather than an error. It also means multiplying every number by the device scale
factor, because the a11y tree reports **points** (e.g. 402x874) while screenshots come
back at **3x** (1206x2622).

This script takes points, resolves the scale factor from the actual image, and does the
arithmetic. A tight crop is also *cheaper* than the alternative — a `full`-size
screenshot is 3-4 image tiles (~5K tokens) where a 320pt band is one small tile.

Usage Examples:
    # Capture fresh and crop a 120pt-tall band starting 400pt down (full width)
    sim run crop.py --region "400 120"

    # Crop an existing screenshot
    sim run crop.py --region "400 120" --from /tmp/full.png

    # Narrow to a horizontal slice too (x=16pt, width=200pt)
    sim run crop.py --region "400 120" --x 16 --w 200

    # Offline (no simulator booted): state the scale factor explicitly
    sim run crop.py --region "400 120" --from shot.png --scale 3

Output Format:
    Cropped 402x120pt at (0, 400) -> <artifacts>/sim-crop-20260803-141530.png (1206x360px, 3.0x)

Notes:
- Uses `sips` (macOS built-in). No Pillow — per the project rule that image processing
  goes through sips or the skill scripts.
- Files go in SIM_ARTIFACT_DIR, which `sim run` sets, or else in a new private temporary
  folder.
- The scale factor is derived from image pixels / device points, so it stays correct even
  when --from points at an already-downscaled screenshot.
- The crop is clamped to the image bounds; a region entirely outside it is an error.
"""

import argparse
import json
import os
import subprocess
import sys
import tempfile
from datetime import datetime
from pathlib import Path

from common import get_device_screen_size, get_png_size, resolve_udid


def capture_full_screenshot(udid: str, output_path: str) -> str:
    """Capture a full-resolution screenshot (no downscaling — we crop instead).

    Args:
        udid: Device UDID
        output_path: Where to write the PNG

    Returns:
        The output path

    Raises:
        RuntimeError: If capture fails
    """
    try:
        subprocess.run(
            ["xcrun", "simctl", "io", udid, "screenshot", output_path],
            capture_output=True,
            text=True,
            check=True,
        )
    except subprocess.CalledProcessError as e:
        raise RuntimeError(f"Screenshot capture failed: {e.stderr.strip()}") from None

    return output_path


def parse_region(value: str) -> tuple[float, float]:
    """Parse a "Y H" region string into (y, height) in points.

    Accepts space- or comma-separated values so it matches the coordinate flags
    on navigator.py / gesture.py.

    Args:
        value: e.g. "400 120" or "400,120"

    Returns:
        Tuple of (y, height) in points

    Raises:
        ValueError: If the string isn't two numbers
    """
    parts = [p for p in value.replace(",", " ").split() if p]
    if len(parts) != 2:
        raise ValueError(f'--region takes exactly two numbers ("Y H"), got: "{value}"')

    try:
        y, height = float(parts[0]), float(parts[1])
    except ValueError:
        raise ValueError(f'--region values must be numbers, got: "{value}"') from None

    if height <= 0:
        raise ValueError(f"--region height must be positive, got: {height}")

    return (y, height)


def crop_region(
    source: str,
    output: str,
    scale: float,
    x_pt: float,
    y_pt: float,
    w_pt: float,
    h_pt: float,
) -> tuple[int, int]:
    """Crop a point-addressed rect out of an image with sips.

    Args:
        source: Input image path
        output: Output image path
        scale: Pixels per point
        x_pt, y_pt: Top-left of the crop, in points
        w_pt, h_pt: Size of the crop, in points

    Returns:
        Tuple of (width, height) of the cropped image in pixels

    Raises:
        ValueError: If the region lies entirely outside the image
        RuntimeError: If sips fails, or silently declines to crop
    """
    img_w, img_h = get_png_size(source)

    x_px, y_px = int(round(x_pt * scale)), int(round(y_pt * scale))
    w_px, h_px = int(round(w_pt * scale)), int(round(h_pt * scale))

    if x_px >= img_w or y_px >= img_h:
        raise ValueError(
            f"Region starts at ({x_px}, {y_px})px, outside the {img_w}x{img_h}px image"
        )

    # Clamp to the image so a slightly-too-tall band still produces a usable crop
    w_px = max(1, min(w_px, img_w - x_px))
    h_px = max(1, min(h_px, img_h - y_px))

    # sips has a degenerate case at exactly the far edge: with a NONZERO offset, when
    # offset == imgSize - cropSize it silently emits the UNCROPPED image (verified on
    # macOS 26 at three crop heights — offset-1 and offset+1 both crop correctly, only the
    # exact boundary fails). Offset 0 spanning the whole axis is the ordinary "don't crop
    # this axis" case and is unaffected. Give up one pixel at the edge rather than return a
    # full screenshot that looks like a legitimate crop.
    if y_px > 0 and y_px + h_px == img_h and h_px > 1:
        h_px -= 1
    if x_px > 0 and x_px + w_px == img_w and w_px > 1:
        w_px -= 1

    # sips argument order is the trap this script exists to hide:
    # --cropOffset is Y then X; -c is HEIGHT then WIDTH.
    try:
        subprocess.run(
            [
                "sips",
                "--cropOffset",
                str(y_px),
                str(x_px),
                "-c",
                str(h_px),
                str(w_px),
                source,
                "--out",
                output,
            ],
            capture_output=True,
            text=True,
            check=True,
        )
    except subprocess.CalledProcessError as e:
        raise RuntimeError(f"sips crop failed: {e.stderr.strip()}") from None

    out_w, out_h = get_png_size(output)

    # Backstop for the silent no-op above: never hand back a full-size image as a "crop".
    if (out_w, out_h) == (img_w, img_h) and (w_px, h_px) != (img_w, img_h):
        raise RuntimeError(
            f"sips returned the uncropped {img_w}x{img_h}px image for a "
            f"{w_px}x{h_px}px request at ({x_px}, {y_px}) — refusing to report it as a crop"
        )

    return (out_w, out_h)


def main():
    """Main entry point."""
    parser = argparse.ArgumentParser(
        description="Crop a screen region addressed in logical points (not device pixels)"
    )
    parser.add_argument(
        "--region",
        required=True,
        metavar='"Y H"',
        help='Vertical band in points: "Y H" or "Y,H" (e.g. "400 120")',
    )
    parser.add_argument(
        "--x", type=float, default=0.0, help="Left edge in points (default: 0)"
    )
    parser.add_argument(
        "--w",
        type=float,
        help="Width in points (default: full device width from the left edge)",
    )
    parser.add_argument(
        "--from",
        dest="source",
        help="Crop this image instead of capturing a fresh screenshot",
    )
    parser.add_argument(
        "-o", "--output", help="Output path (default: timestamped in the run's artifact folder)"
    )
    parser.add_argument(
        "--scale",
        type=float,
        help="Pixels per point (default: derived from image size / device size)",
    )
    parser.add_argument(
        "--keep-source",
        action="store_true",
        help="Keep the intermediate full screenshot (default: deleted after cropping)",
    )
    parser.add_argument("--json", action="store_true", help="Machine-readable output")
    parser.add_argument(
        "--udid", help="Device UDID (auto-detects booted simulator if not provided)"
    )

    args = parser.parse_args()

    try:
        y_pt, h_pt = parse_region(args.region)
    except ValueError as e:
        print(f"Error: {e}")
        sys.exit(1)

    timestamp = datetime.now().strftime("%Y%m%d-%H%M%S")

    # Resolve the device only when we actually need it: to capture, or to derive scale.
    udid = None
    device_w = device_h = None
    if args.source is None or args.scale is None:
        try:
            udid = resolve_udid(args.udid)
            device_w, device_h = get_device_screen_size(udid)
        except RuntimeError as e:
            if args.source is not None and args.scale is None:
                print(f"Error: no device to derive the scale factor from ({e})")
                print("Pass --scale explicitly (screenshots are typically 3x) to crop offline.")
            else:
                print(f"Error: {e}")
            sys.exit(1)

    out_dir = os.environ.get("SIM_ARTIFACT_DIR") or tempfile.mkdtemp(prefix="sim-crop-")
    Path(out_dir).mkdir(parents=True, exist_ok=True)

    temp_source = None
    if args.source:
        source = args.source
        if not Path(source).exists():
            print(f"Error: image not found: {source}")
            sys.exit(1)
    else:
        temp_source = str(Path(out_dir) / f"sim-full-{timestamp}.png")
        try:
            source = capture_full_screenshot(udid, temp_source)
        except RuntimeError as e:
            print(f"Error: {e}")
            sys.exit(1)

    try:
        img_w, img_h = get_png_size(source)
    except RuntimeError as e:
        print(f"Error: {e}")
        sys.exit(1)

    # Derive the scale factor from the actual image, so an already-downscaled
    # --from image still crops at the right place.
    if args.scale is not None:
        scale = args.scale
    else:
        scale = img_w / device_w

    if scale <= 0:
        print(f"Error: computed a non-positive scale factor ({scale})")
        sys.exit(1)

    w_pt = args.w if args.w is not None else (img_w / scale) - args.x
    if w_pt <= 0:
        print(f"Error: width must be positive, got {w_pt}pt (is --x past the right edge?)")
        sys.exit(1)

    output = args.output or str(Path(out_dir) / f"sim-crop-{timestamp}.png")

    try:
        out_w, out_h = crop_region(source, output, scale, args.x, y_pt, w_pt, h_pt)
    except (ValueError, RuntimeError) as e:
        print(f"Error: {e}")
        sys.exit(1)
    finally:
        if temp_source and not args.keep_source:
            Path(temp_source).unlink(missing_ok=True)

    # Report what was actually cropped, not what was asked for — a clamped band is still
    # a valid result, but claiming the requested size would misrepresent it.
    actual_w_pt, actual_h_pt = out_w / scale, out_h / scale
    if (round(actual_w_pt, 1), round(actual_h_pt, 1)) != (round(w_pt, 1), round(h_pt, 1)):
        print(
            f"Note: clamped to the image bounds — asked for {w_pt:g}x{h_pt:g}pt, "
            f"got {actual_w_pt:g}x{actual_h_pt:g}pt"
        )

    if args.json:
        print(
            json.dumps(
                {
                    "output": output,
                    "region_points": {
                        "x": args.x,
                        "y": y_pt,
                        "w": round(actual_w_pt, 2),
                        "h": round(actual_h_pt, 2),
                    },
                    "requested_points": {"x": args.x, "y": y_pt, "w": w_pt, "h": h_pt},
                    "output_pixels": {"width": out_w, "height": out_h},
                    "scale": scale,
                    "source_pixels": {"width": img_w, "height": img_h},
                    "device_points": (
                        {"width": device_w, "height": device_h} if device_w else None
                    ),
                }
            )
        )
    else:
        print(
            f"Cropped {actual_w_pt:g}x{actual_h_pt:g}pt at ({args.x:g}, {y_pt:g}) -> {output} "
            f"({out_w}x{out_h}px, {scale:g}x)"
        )


if __name__ == "__main__":
    main()
