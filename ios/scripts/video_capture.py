#!/usr/bin/env python3
"""
Video Capture for iOS Simulator Testing

Records simulator video via `simctl io recordVideo` and extracts readable PNG
frames via ffmpeg. Built for catching transient states (one-frame flashes,
loading gates, animation glitches) that screenshot cadence (~0.3s) misses.

Usage:
    # 1. Start recording (detached; survives across tool calls)
    python scripts/video_capture.py start

    # 2. Perform the action (launch app, tap, navigate...)

    # 3. Stop and finalize the .mov
    python scripts/video_capture.py stop

    # 4. Extract only frames that CHANGED (default) or at a fixed rate
    python scripts/video_capture.py extract /tmp/sim-video-<ts>.mov
    python scripts/video_capture.py extract /tmp/sim-video-<ts>.mov --mode fps --fps 10

Requires ffmpeg (`brew install ffmpeg`) for extraction; recording itself is
pure simctl.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from datetime import datetime
from pathlib import Path

from common import resolve_udid

# Scale factors matching the screenshot size presets (see screenshot_utils.py)
SIZE_PRESETS = {"full": 1.0, "half": 0.5, "quarter": 0.25, "thumb": 0.1}

STATE_FILE = Path(tempfile.gettempdir()) / "sim-video-capture-state.json"

# recordVideo needs a beat after spawn before it's actually capturing frames
WARMUP_SECONDS = 1.5


def _fail(message: str, as_json: bool) -> None:
    if as_json:
        print(json.dumps({"success": False, "error": message}))
    else:
        print(f"Error: {message}", file=sys.stderr)
    sys.exit(1)


def _require_ffmpeg(as_json: bool) -> None:
    if shutil.which("ffmpeg") is None:
        _fail("ffmpeg not found. Install with: brew install ffmpeg", as_json)


def cmd_start(args: argparse.Namespace) -> None:
    udid = resolve_udid(args.udid)

    if STATE_FILE.exists():
        state = json.loads(STATE_FILE.read_text())
        if _pid_alive(state.get("pid")):
            _fail(
                f"A recording is already running (pid {state['pid']}, {state['output']}). "
                "Run 'stop' first.",
                args.json,
            )
        STATE_FILE.unlink()

    if args.output:
        output = Path(args.output)
    else:
        timestamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        output = Path(tempfile.gettempdir()) / f"sim-video-{timestamp}.mov"

    # The recorder is detached, so nothing else ends it when this start is cut short.
    # The state goes down before the warmup, so `stop` can always find it, and a start
    # that is interrupted or fails before it returns ends its own recorder.
    # SIGTERM (sim's time limit) becomes SystemExit, so it reaches the cleanup too.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(128 + signal.SIGTERM))
    proc = None
    try:
        proc = subprocess.Popen(
            [
                "xcrun",
                "simctl",
                "io",
                udid,
                "recordVideo",
                "--codec",
                "h264",
                "--force",
                str(output),
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,  # detach so recording survives this script exiting
        )
        STATE_FILE.write_text(
            json.dumps({"pid": proc.pid, "output": str(output), "udid": udid})
        )

        time.sleep(WARMUP_SECONDS)
        if proc.poll() is not None:
            _fail(f"recordVideo exited immediately (code {proc.returncode})", args.json)
    except BaseException:
        if proc is not None:
            _end_recorder(proc)
        STATE_FILE.unlink(missing_ok=True)
        raise

    if args.json:
        print(json.dumps({"success": True, "pid": proc.pid, "output": str(output)}))
    else:
        print(f"Recording started (pid {proc.pid}, warmup done — act now)")
        print(f"Output: {output}")


def cmd_stop(args: argparse.Namespace) -> None:
    if not STATE_FILE.exists():
        _fail("No recording in progress (no state file)", args.json)

    state = json.loads(STATE_FILE.read_text())
    pid = state["pid"]
    output = Path(state["output"])

    if not _pid_alive(pid):
        STATE_FILE.unlink()
        _fail(f"Recorder (pid {pid}) already exited — {output} may be incomplete", args.json)

    # SIGINT (not SIGKILL) — recordVideo finalizes the moov atom on interrupt;
    # a hard kill leaves an unreadable file.
    os.kill(pid, signal.SIGINT)
    for _ in range(100):
        if not _pid_alive(pid):
            break
        time.sleep(0.1)
    else:
        _fail(f"Recorder (pid {pid}) did not exit within 10s", args.json)

    STATE_FILE.unlink()

    if not output.exists() or output.stat().st_size < 1024:
        _fail(f"Recording file missing or empty: {output}", args.json)

    duration = _probe_duration(output)
    if args.json:
        print(
            json.dumps(
                {
                    "success": True,
                    "output": str(output),
                    "duration_s": duration,
                    "size_bytes": output.stat().st_size,
                }
            )
        )
    else:
        print(f"Recording stopped: {output}")
        print(f"Duration: {duration:.2f}s, size: {output.stat().st_size // 1024}KB")
        print(f"Next: python scripts/video_capture.py extract {output}")


def cmd_extract(args: argparse.Namespace) -> None:
    _require_ffmpeg(args.json)

    video = Path(args.video)
    if not video.exists():
        _fail(f"Video not found: {video}", args.json)

    if args.out_dir:
        out_dir = Path(args.out_dir)
    else:
        out_dir = video.parent / f"{video.stem}-frames"
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True)

    scale = SIZE_PRESETS.get(args.size, 0.5)
    filters = []
    if args.mode == "scene":
        # eq(n,0) always keeps the first frame (scene score compares to the
        # previous frame, so frame 0 would otherwise never be selected)
        filters.append(f"select='eq(n,0)+gt(scene,{args.scene_threshold})'")
    else:
        filters.append(f"fps={args.fps}")
    if scale != 1.0:
        filters.append(f"scale=iw*{scale}:ih*{scale}")
    filters.append("showinfo")  # logs pts_time per selected frame

    result = subprocess.run(
        [
            "ffmpeg",
            "-hide_banner",
            "-i",
            str(video),
            "-vf",
            ",".join(filters),
            "-fps_mode",
            "vfr",  # simulator recordings are variable-frame-rate
            str(out_dir / "frame_%03d.png"),
        ],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        _fail(f"ffmpeg failed:\n{result.stderr[-2000:]}", args.json)

    timestamps = [float(t) for t in re.findall(r"pts_time:([0-9.]+)", result.stderr)]
    frames = sorted(out_dir.glob("frame_*.png"))

    # Rename frames to embed their timestamp: frame_002_t0.417s.png
    labeled = []
    for i, frame in enumerate(frames):
        ts = timestamps[i] if i < len(timestamps) else None
        if ts is not None:
            new_path = frame.with_name(f"{frame.stem}_t{ts:.3f}s.png")
            frame.rename(new_path)
            labeled.append({"path": str(new_path), "time_s": ts})
        else:
            labeled.append({"path": str(frame), "time_s": None})

    duration = _probe_duration(video)
    if args.json:
        print(
            json.dumps(
                {
                    "success": True,
                    "mode": args.mode,
                    "video_duration_s": duration,
                    "frame_count": len(labeled),
                    "frames": labeled,
                }
            )
        )
    else:
        print(f"Extracted {len(labeled)} frames from {duration:.2f}s video ({args.mode} mode)")
        for entry in labeled:
            ts = f"t={entry['time_s']:.3f}s" if entry["time_s"] is not None else "t=?"
            print(f"  {ts}  {entry['path']}")
        if args.mode == "scene" and len(labeled) <= 1:
            print("Note: no visual changes detected — screen was stable for the whole recording")
        if len(labeled) > args.max_frames:
            print(
                f"Warning: {len(labeled)} frames exceeds --max-frames {args.max_frames}. "
                f"Read selectively, or re-run with a higher --scene-threshold / lower --fps."
            )


def _pid_alive(pid: int | None) -> bool:
    if not pid:
        return False
    try:
        os.kill(pid, 0)
        return True
    except (OSError, ProcessLookupError):
        return False


def _end_recorder(proc: subprocess.Popen) -> None:
    """Ends a recorder that a failed start leaves behind: SIGINT, then SIGKILL after 3 s.

    Under 5 s, because sim.sh's time limit kills this script 5 s after its SIGTERM.
    """
    if proc.poll() is not None:
        return
    proc.send_signal(signal.SIGINT)
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


def _probe_duration(video: Path) -> float:
    result = subprocess.run(
        [
            "ffprobe",
            "-v",
            "quiet",
            "-show_entries",
            "format=duration",
            "-of",
            "csv=p=0",
            str(video),
        ],
        capture_output=True,
        text=True,
    )
    try:
        return float(result.stdout.strip())
    except ValueError:
        return 0.0


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Record simulator video and extract frames for transient-state verification"
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    start = subparsers.add_parser("start", help="Start a detached recording")
    start.add_argument("--udid", help="Device UDID (auto-detects booted)")
    start.add_argument("-o", "--output", help="Output .mov path (default: /tmp timestamped)")
    start.add_argument("--json", action="store_true")

    stop = subparsers.add_parser("stop", help="Stop recording and finalize the .mov")
    stop.add_argument("--json", action="store_true")

    extract = subparsers.add_parser("extract", help="Extract PNG frames from a recording")
    extract.add_argument("video", help="Path to .mov recording")
    extract.add_argument(
        "--mode",
        choices=["scene", "fps"],
        default="scene",
        help="scene: only frames that changed (default, best for flash-hunting); "
        "fps: fixed-rate sampling (best for animations)",
    )
    extract.add_argument(
        "--scene-threshold",
        type=float,
        default=0.003,
        help="Scene-change sensitivity, 0-1 (default 0.003; raise if too many frames)",
    )
    extract.add_argument("--fps", type=float, default=10, help="Frames/sec for fps mode")
    extract.add_argument(
        "--size",
        choices=list(SIZE_PRESETS),
        default="half",
        help="Frame scale preset, matches screenshot sizing (default: half)",
    )
    extract.add_argument("--out-dir", help="Frame output dir (default: <video>-frames/)")
    extract.add_argument(
        "--max-frames",
        type=int,
        default=24,
        help="Warn when extraction exceeds this many frames (default 24)",
    )
    extract.add_argument("--json", action="store_true")

    args = parser.parse_args()
    {"start": cmd_start, "stop": cmd_stop, "extract": cmd_extract}[args.command](args)


if __name__ == "__main__":
    main()
