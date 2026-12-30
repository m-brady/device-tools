#!/usr/bin/env python3
"""
iOS Simulator Log Monitoring and Analysis

Real-time log streaming from iOS simulators with intelligent filtering, error detection,
and token-efficient summarization. Enhanced version of app_state_capture.py's log capture.

Features:
- Real-time log streaming from booted simulators
- Smart filtering by app bundle ID, subsystem, category, severity
- Error/warning classification and deduplication
- Duration-based or continuous follow mode
- Token-efficient summaries with full logs saved to file

Usage Examples:
    # Monitor app logs in real-time (follow mode)
    python scripts/log_monitor.py --app com.myapp.MyApp --follow

    # Capture logs for specific duration
    python scripts/log_monitor.py --app com.myapp.MyApp --duration 30s

    # Extract errors and warnings only from last 5 minutes
    python scripts/log_monitor.py --severity error,warning --last 5m

    # Save logs to file
    python scripts/log_monitor.py --app com.myapp.MyApp --duration 1m --output logs/

    # Verbose output with full log lines
    python scripts/log_monitor.py --app com.myapp.MyApp --verbose
"""

from __future__ import annotations

import argparse
import json
import re
import signal
import subprocess
import sys
import tempfile
import threading
from datetime import datetime
from pathlib import Path

from common import get_app_executable


class LogMonitor:
    """Monitor and analyze iOS simulator logs with intelligent filtering."""

    def __init__(
        self,
        app_bundle_id: str | None = None,
        device_udid: str | None = None,
        severity_filter: list[str] | None = None,
    ):
        """
        Initialize log monitor.

        Args:
            app_bundle_id: Filter logs by app bundle ID, or by a process name (no dots)
            device_udid: Device UDID (uses booted if not specified)
            severity_filter: List of severities to include (error, warning, info, debug)
        """
        self.app_bundle_id = app_bundle_id
        self.device_udid = device_udid or "booted"
        self.severity_filter = severity_filter or ["error", "warning", "info", "debug"]

        self.log_lines: list[str] = []
        self.errors: list[str] = []
        self.warnings: list[str] = []
        self.info_messages: list[str] = []

        self.error_count = 0
        self.warning_count = 0
        self.info_count = 0
        self.debug_count = 0
        self.total_lines = 0

        self.seen_messages: set[str] = set()

        self.log_process: subprocess.Popen | None = None
        self.interrupted = False
        self.deadline_passed = False

    def process_name(self) -> str | None:
        """The process to filter by, or None. Raises RuntimeError for an unknown app."""
        if self.app_bundle_id and "." in self.app_bundle_id:
            return get_app_executable(self.app_bundle_id, self.device_udid)
        return self.app_bundle_id

    def parse_time_duration(self, duration_str: str) -> float:
        """
        Parse duration string to seconds.

        Args:
            duration_str: Duration like "30s", "5m", "1h"

        Returns:
            Duration in seconds
        """
        match = re.match(r"(\d+)([smh])", duration_str.lower())
        if not match:
            raise ValueError(
                f"Invalid duration format: {duration_str}. Use format like '30s', '5m', '1h'"
            )

        value, unit = match.groups()
        value = int(value)

        if unit == "s":
            return value
        if unit == "m":
            return value * 60
        if unit == "h":
            return value * 3600

        return 0

    def classify_log_line(self, line: str) -> str | None:
        """
        Classify log line by severity.

        Args:
            line: Log line to classify

        Returns:
            Severity level (error, warning, info, debug) or None
        """
        line_lower = line.lower()

        error_patterns = [
            r"\berror\b",
            r"\bfault\b",
            r"\bfailed\b",
            r"\bexception\b",
            r"\bcrash\b",
            r"❌",
        ]

        warning_patterns = [r"\bwarning\b", r"\bwarn\b", r"\bdeprecated\b", r"⚠️"]

        info_patterns = [r"\binfo\b", r"\bnotice\b", r"ℹ️"]

        for pattern in error_patterns:
            if re.search(pattern, line_lower):
                return "error"

        for pattern in warning_patterns:
            if re.search(pattern, line_lower):
                return "warning"

        for pattern in info_patterns:
            if re.search(pattern, line_lower):
                return "info"

        return "debug"

    def deduplicate_message(self, line: str) -> bool:
        """
        Check if message is duplicate.

        Args:
            line: Log line

        Returns:
            True if this is a new message, False if duplicate
        """
        # Create signature by removing timestamps and process IDs
        signature = re.sub(r"\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}", "", line)
        signature = re.sub(r"\[\d+\]", "", signature)
        signature = re.sub(r"\s+", " ", signature).strip()

        if signature in self.seen_messages:
            return False

        self.seen_messages.add(signature)
        return True

    def process_log_line(self, line: str):
        """
        Process a single log line.

        Args:
            line: Log line to process
        """
        # log prints these headers even when nothing matches.
        if not line.strip() or line.startswith(("Filtering the log data", "Timestamp  ")):
            return

        self.total_lines += 1
        self.log_lines.append(line)

        severity = self.classify_log_line(line)

        if severity not in self.severity_filter:
            return

        if severity in ["error", "warning"] and not self.deduplicate_message(line):
            return

        if severity == "error":
            self.error_count += 1
            self.errors.append(line)
        elif severity == "warning":
            self.warning_count += 1
            self.warnings.append(line)
        elif severity == "info":
            self.info_count += 1
            if len(self.info_messages) < 20:
                self.info_messages.append(line)
        else:  # debug
            self.debug_count += 1

    def stream_logs(
        self,
        follow: bool = False,
        duration: float | None = None,
        last_seconds: int | None = None,
    ) -> bool:
        """
        Stream logs from simulator.

        Args:
            follow: Follow mode (continuous streaming)
            duration: Capture duration in seconds
            last_seconds: Show the logs of the last N seconds instead of streaming

        Returns:
            True if successful. A stop by the duration or Ctrl-C is a success; a log
            command that fails or ends by itself is not.
        """
        try:
            process_name = self.process_name()
        except RuntimeError as e:
            print(f"Error: {e}", file=sys.stderr)
            return False

        cmd = ["xcrun", "simctl", "spawn", self.device_udid, "log"]
        # log stream cannot start in the past; log show prints what is stored and exits.
        cmd.extend(["show", "--last", f"{last_seconds}s"] if last_seconds is not None else ["stream"])

        if process_name:
            cmd.extend(["--predicate", f'process == "{process_name}"'])

        def signal_handler(sig, frame):
            self.interrupted = True
            if self.log_process:
                self.log_process.terminate()

        signal.signal(signal.SIGINT, signal_handler)

        # A file, not a pipe: nobody reads stderr until the end, and a full pipe blocks.
        stderr = tempfile.TemporaryFile(mode="w+")
        try:
            self.log_process = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=stderr,
                text=True,
                bufsize=1,  # Line buffered
            )

            start_time = datetime.now()

            # Watchdog: readline() blocks until a line arrives, so a filtered stream
            # that matches nothing would never hit the duration check below. Terminate
            # the stream from a timer so readline unblocks at the deadline regardless.
            watchdog = None
            if duration:
                watchdog = threading.Timer(duration, self._stop_at_deadline)
                watchdog.daemon = True
                watchdog.start()

            for line in iter(self.log_process.stdout.readline, ""):
                if not line:
                    break

                self.process_log_line(line.rstrip())

                if follow:
                    severity = self.classify_log_line(line)
                    if severity in self.severity_filter:
                        print(line.rstrip())

                if duration and (datetime.now() - start_time).total_seconds() >= duration:
                    self._stop_at_deadline()
                    break

                if self.interrupted:
                    break

            if watchdog:
                watchdog.cancel()

            stop_requested = self.interrupted or self.deadline_passed
            if stop_requested:
                self.log_process.terminate()
            try:
                status = self.log_process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.log_process.kill()
                status = self.log_process.wait()

            # `log stream` never ends on its own, so an end nobody asked for is a failure
            # even with status 0 (the simulator shut down, for example).
            if stop_requested or (last_seconds is not None and status == 0):
                return True
            stderr.seek(0)
            detail = stderr.read().strip()
            print(f"Error: the log command ended with status {status}\n{detail}", file=sys.stderr)
            return False

        except Exception as e:
            print(f"Error streaming logs: {e}", file=sys.stderr)
            return False

        finally:
            if self.log_process:
                self.log_process.terminate()
            stderr.close()

    def _stop_at_deadline(self):
        # A command that already ended by itself failed; the deadline does not excuse it.
        if self.log_process.poll() is None:
            self.deadline_passed = True
            self.log_process.terminate()

    def get_summary(self, verbose: bool = False) -> str:
        """
        Get log summary.

        Args:
            verbose: Include full log details

        Returns:
            Formatted summary string
        """
        lines = []

        if self.app_bundle_id:
            lines.append(f"Logs for: {self.app_bundle_id}")
        else:
            lines.append("Logs for: All processes")

        lines.append(f"Total lines: {self.total_lines}")
        lines.append(
            f"Errors: {self.error_count}, Warnings: {self.warning_count}, Info: {self.info_count}"
        )

        if self.errors:
            lines.append(f"\nTop Errors ({len(self.errors)}):")
            for error in self.errors[:5]:
                lines.append(f"  ❌ {error[:120]}")

        if self.warnings:
            lines.append(f"\nTop Warnings ({len(self.warnings)}):")
            for warning in self.warnings[:5]:
                lines.append(f"  ⚠️  {warning[:120]}")

        if verbose and self.log_lines:
            lines.append("\n=== Recent Log Lines ===")
            for line in self.log_lines[-50:]:
                lines.append(line)

        return "\n".join(lines)

    def get_json_output(self) -> dict:
        """Get log results as JSON."""
        return {
            "app_bundle_id": self.app_bundle_id,
            "device_udid": self.device_udid,
            "statistics": {
                "total_lines": self.total_lines,
                "errors": self.error_count,
                "warnings": self.warning_count,
                "info": self.info_count,
                "debug": self.debug_count,
            },
            "errors": self.errors[:20],
            "warnings": self.warnings[:20],
            "sample_logs": self.log_lines[-50:],
        }

    def save_logs(self, output_dir: str) -> str:
        """
        Save logs to file.

        Args:
            output_dir: Directory to save logs

        Returns:
            Path to saved log file
        """
        output_path = Path(output_dir)
        output_path.mkdir(parents=True, exist_ok=True)

        timestamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        app_name = self.app_bundle_id.split(".")[-1] if self.app_bundle_id else "simulator"
        log_file = output_path / f"{app_name}-{timestamp}.log"

        with open(log_file, "w") as f:
            f.write("\n".join(self.log_lines))

        json_file = output_path / f"{app_name}-{timestamp}-summary.json"
        with open(json_file, "w") as f:
            json.dump(self.get_json_output(), f, indent=2)

        return str(log_file)


def main():
    """Main entry point."""
    parser = argparse.ArgumentParser(
        description="Monitor and analyze iOS simulator logs",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  # Monitor app in real-time
  python scripts/log_monitor.py --app com.myapp.MyApp --follow

  # Capture logs for 30 seconds
  python scripts/log_monitor.py --app com.myapp.MyApp --duration 30s

  # Show errors/warnings from last 5 minutes
  python scripts/log_monitor.py --severity error,warning --last 5m

  # Save logs to file
  python scripts/log_monitor.py --app com.myapp.MyApp --duration 1m --output logs/
        """,
    )

    parser.add_argument(
        "--app", dest="app_bundle_id", help="App bundle ID, or process name, to filter logs"
    )
    parser.add_argument("--device-udid", help="Device UDID (uses booted if not specified)")
    parser.add_argument(
        "--severity", help="Comma-separated severity levels (error,warning,info,debug)"
    )

    time_group = parser.add_mutually_exclusive_group()
    time_group.add_argument(
        "--follow", action="store_true", help="Follow mode (continuous streaming)"
    )
    time_group.add_argument("--duration", help="Capture duration (e.g., 30s, 5m, 1h)")
    time_group.add_argument(
        "--last", help="Show the stored logs of this long ago until now (e.g., 5m)"
    )

    parser.add_argument("--output", help="Save logs to directory")
    parser.add_argument("--verbose", action="store_true", help="Show detailed output")
    parser.add_argument("--json", action="store_true", help="Output as JSON")

    args = parser.parse_args()

    severity_filter = None
    if args.severity:
        severity_filter = [s.strip().lower() for s in args.severity.split(",")]

    monitor = LogMonitor(
        app_bundle_id=args.app_bundle_id,
        device_udid=args.device_udid,
        severity_filter=severity_filter,
    )

    try:
        duration = monitor.parse_time_duration(args.duration) if args.duration else None
        last_seconds = monitor.parse_time_duration(args.last) if args.last else None
    except ValueError as e:
        print(f"Error: {e}", file=sys.stderr)
        sys.exit(2)

    print("Monitoring logs...", file=sys.stderr)
    if args.app_bundle_id:
        print(f"App: {args.app_bundle_id}", file=sys.stderr)

    success = monitor.stream_logs(follow=args.follow, duration=duration, last_seconds=last_seconds)

    if not success:
        sys.exit(1)

    if args.output:
        log_file = monitor.save_logs(args.output)
        print(f"\nLogs saved to: {log_file}", file=sys.stderr)

    if not args.follow:
        if args.json:
            print(json.dumps(monitor.get_json_output(), indent=2))
        else:
            print("\n" + monitor.get_summary(verbose=args.verbose))

    sys.exit(0)


if __name__ == "__main__":
    main()
