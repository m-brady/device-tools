"""
Common utilities shared across iOS simulator scripts.

This module centralizes genuinely reused code patterns to eliminate duplication
while respecting Jackson's Law - no over-abstraction, only truly shared logic.

Organization:
- device_utils: Device detection, command building, coordinate transformation
- idb_utils: IDB-specific operations (accessibility tree, element manipulation)
- screenshot_utils: Screenshot capture with file and inline modes
"""

from .device_utils import (
    build_idb_command,
    build_simctl_command,
    get_app_executable,
    get_booted_device_udid,
    get_device_screen_size,
    list_simulators,
    parse_coords,
    resolve_udid,
    transform_screenshot_coords,
)
from .idb_utils import (
    count_elements,
    flatten_tree,
    get_accessibility_tree,
    get_screen_size,
)
from .screenshot_utils import (
    capture_screenshot,
    format_screenshot_result,
    generate_screenshot_name,
    get_png_size,
    get_size_preset,
    resize_screenshot,
)

__all__ = [
    "build_idb_command",
    "build_simctl_command",
    "capture_screenshot",
    "count_elements",
    "flatten_tree",
    "format_screenshot_result",
    "generate_screenshot_name",
    "get_accessibility_tree",
    "get_app_executable",
    "get_booted_device_udid",
    "get_device_screen_size",
    "get_png_size",
    "get_screen_size",
    "get_size_preset",
    "list_simulators",
    "parse_coords",
    "resize_screenshot",
    "resolve_udid",
    "transform_screenshot_coords",
]
