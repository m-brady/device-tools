#!/usr/bin/env python3
"""
Screenshot utilities with dual-mode support.

Provides unified screenshot handling with:
- File-based mode: Persistent artifacts for test documentation
- Inline base64 mode: Vision-based automation for agent analysis
- Size presets: Token optimization (full/half/quarter/thumb)
- Semantic naming: {appName}_{screenName}_{state}_{timestamp}.png

Resizes with sips (macOS built-in), never Pillow.
"""

from __future__ import annotations

import base64
import os
import shutil
import subprocess
import tempfile
from datetime import datetime
from pathlib import Path
from typing import Any


def generate_screenshot_name(
    app_name: str | None = None,
    screen_name: str | None = None,
    state: str | None = None,
    timestamp: str | None = None,
    extension: str = "png",
) -> str:
    """Generate semantic screenshot filename.

    Format: {appName}_{screenName}_{state}_{timestamp}.{ext}
    Falls back to: screenshot_{timestamp}.{ext}

    Args:
        app_name: Application name (e.g., 'MyApp')
        screen_name: Screen name (e.g., 'Login')
        state: State description (e.g., 'Empty', 'Filled', 'Error')
        timestamp: ISO timestamp (uses current time if None)
        extension: File extension (default: 'png')

    Returns:
        Semantic filename ready for safe file creation

    Example:
        name = generate_screenshot_name('MyApp', 'Login', 'Empty')
        # Returns: 'MyApp_Login_Empty_20251028-143052.png'

        name = generate_screenshot_name()
        # Returns: 'screenshot_20251028-143052.png'
    """
    if timestamp is None:
        timestamp = datetime.now().strftime("%Y%m%d-%H%M%S")

    if app_name or screen_name or state:
        parts = [app_name, screen_name, state]
        parts = [p for p in parts if p]
        name = "_".join(parts) + f"_{timestamp}"
    else:
        name = f"screenshot_{timestamp}"

    return f"{name}.{extension}"


def get_size_preset(size: str = "half") -> tuple[float, float]:
    """Get scale factors for size preset.

    Args:
        size: 'full', 'half', 'quarter', 'thumb'

    Returns:
        Tuple of (scale_x, scale_y) for resizing

    Example:
        scale_x, scale_y = get_size_preset('half')
        # Returns: (0.5, 0.5)
    """
    presets = {
        "full": (1.0, 1.0),
        "half": (0.5, 0.5),
        "quarter": (0.25, 0.25),
        "thumb": (0.1, 0.1),
    }
    return presets.get(size, (0.5, 0.5))


def get_png_size(path: str) -> tuple[int, int]:
    """Read pixel dimensions of an image via sips.

    Raises:
        RuntimeError: If sips can't read the file
    """
    result = subprocess.run(
        ["sips", "-g", "pixelWidth", "-g", "pixelHeight", path],
        check=False,
        capture_output=True,
        text=True,
    )
    size = {}
    for line in result.stdout.splitlines():
        key, _, value = line.strip().partition(": ")
        if key in ("pixelWidth", "pixelHeight") and value.isdigit():
            size[key] = int(value)

    if result.returncode != 0 or len(size) != 2:
        raise RuntimeError(f"sips could not read {path}: {result.stderr.strip()}")

    return (size["pixelWidth"], size["pixelHeight"])


def resize_screenshot(input_path: str, output_path: str, size: str = "half") -> tuple[int, int]:
    """Write a copy of a screenshot at a size preset.

    Args:
        input_path: Path to original screenshot
        output_path: Output path
        size: 'full', 'half', 'quarter', 'thumb'

    Returns:
        Tuple of (width, height) of the copy in pixels

    Raises:
        RuntimeError: If sips fails
    """
    if size == "full":
        shutil.copyfile(input_path, output_path)
        return get_png_size(output_path)

    width, height = get_png_size(input_path)
    scale_x, scale_y = get_size_preset(size)
    # sips takes the height first.
    result = subprocess.run(
        ["sips", "-z", str(int(height * scale_y)), str(int(width * scale_x))]
        + [input_path, "--out", output_path],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise RuntimeError(f"sips could not resize {input_path}: {result.stderr.strip()}")

    return get_png_size(output_path)


def capture_screenshot(
    udid: str,
    output_path: str | None = None,
    size: str = "half",
    inline: bool = False,
    app_name: str | None = None,
    screen_name: str | None = None,
    state: str | None = None,
) -> dict[str, Any]:
    """Capture screenshot with flexible output modes.

    Supports both file-based (persistent artifacts) and inline base64 modes
    (for vision-based automation).

    Args:
        udid: Device UDID
        output_path: File path for file mode (generates semantic name if None)
        size: 'full', 'half', 'quarter', 'thumb' (default: 'half')
        inline: If True, returns base64 data instead of saving to file
        app_name: App name for semantic naming
        screen_name: Screen name for semantic naming
        state: State description for semantic naming

    Returns:
        Dict with mode-specific fields:

        File mode:
        {
            'mode': 'file',
            'file_path': str,
            'size_bytes': int,
            'width': int,
            'height': int,
            'size_preset': str
        }

        Inline mode:
        {
            'mode': 'inline',
            'base64_data': str,
            'mime_type': 'image/png',
            'width': int,
            'height': int,
            'size_preset': str
        }

    Example:
        # File mode
        result = capture_screenshot('ABC123', app_name='MyApp')
        print(f"Saved to: {result['file_path']}")

        # Inline mode
        result = capture_screenshot('ABC123', inline=True, size='half')
        print(f"Screenshot: {result['width']}x{result['height']}")
        print(f"Base64: {result['base64_data'][:50]}...")
    """
    try:
        # A new folder per capture, so two captures at once never share a file, and
        # nothing is left behind on success or on failure.
        with tempfile.TemporaryDirectory(prefix="sim-screenshot-") as temp_dir:
            full_path = str(Path(temp_dir) / "full.png")
            subprocess.run(
                ["xcrun", "simctl", "io", udid, "screenshot", full_path],
                capture_output=True,
                text=True,
                check=True,
            )

            if inline:
                resized_path = str(Path(temp_dir) / "resized.png")
                width, height = resize_screenshot(full_path, resized_path, size)
                return {
                    "mode": "inline",
                    "base64_data": base64.b64encode(Path(resized_path).read_bytes()).decode(),
                    "mime_type": "image/png",
                    "width": width,
                    "height": height,
                    "size_preset": size,
                }

            # The sim wrapper sets SIM_ARTIFACT_DIR. Never default to the working directory,
            # which is the repo root.
            if output_path is None:
                directory = os.environ.get("SIM_ARTIFACT_DIR") or tempfile.mkdtemp(
                    prefix="sim-screenshots-"
                )
                Path(directory).mkdir(parents=True, exist_ok=True)
                output_path = str(
                    Path(directory) / generate_screenshot_name(app_name, screen_name, state)
                )

            width, height = resize_screenshot(full_path, output_path, size)
            return {
                "mode": "file",
                "file_path": output_path,
                "size_bytes": Path(output_path).stat().st_size,
                "width": width,
                "height": height,
                "size_preset": size,
            }

    except subprocess.CalledProcessError as e:
        raise RuntimeError(f"Failed to capture screenshot: {e.stderr}") from e
    except Exception as e:
        raise RuntimeError(f"Screenshot capture error: {e!s}") from e


def format_screenshot_result(result: dict[str, Any]) -> str:
    """Format screenshot result for human-readable output.

    Args:
        result: Result dictionary from capture_screenshot()

    Returns:
        Formatted string for printing

    Example:
        result = capture_screenshot('ABC123', inline=True)
        print(format_screenshot_result(result))
    """
    if result["mode"] == "file":
        return (
            f"Screenshot: {result['file_path']}\n"
            f"Dimensions: {result['width']}x{result['height']}\n"
            f"Size: {result['size_bytes']} bytes"
        )
    return (
        f"Screenshot (inline): {result['width']}x{result['height']}\n"
        f"Base64 length: {len(result['base64_data'])} chars"
    )
