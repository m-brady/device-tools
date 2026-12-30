#!/usr/bin/env python3
"""
One connection to `idb_companion` for a whole script run.

Each `idb` command starts Python, imports idb and connects again. This module starts one
helper instead, on the first call that needs it. The helper runs this same file under the
Python that Homebrew's `idb` runs on, uses idb's own gRPC client, and keeps one channel
open until the script exits. It is not a daemon: it ends with the script.

It is a helper process, and not an import, because the scripts' `python3` and idb's are
different versions, and idb's dependencies hold compiled modules for its own.

idb's Python API is internal and changes without notice (read at idb-cli 1.7.8), so every
function here can answer None: "not done, use the `idb` command". The callers do.
A read may be asked again that way. A tap is only when it was certainly never sent.

SIM_IDB_CLIENT=cli turns this off. SIM_IDB_CLIENT=debug says on stderr why a call fell
back to the command.
"""

from __future__ import annotations

import json
import os
import re
import select
import shutil
import subprocess
import sys
import time

# Longest wait for the helper to connect when the caller has no deadline. A companion that
# is not running yet is started within it, as the `idb` command would.
START_LIMIT = 10

# The `idb` commands ran at most this many bar probes at once.
MAX_CONCURRENT = 12

UDID = re.compile(r"[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}")


class Unavailable(Exception):
    """The helper cannot take requests, and nothing was sent to the device."""


class Lost(Exception):
    """The helper stopped after it was given a request."""


def debug(message: str) -> None:
    if os.environ.get("SIM_IDB_CLIENT") == "debug":
        print(f"idb_client: {message}", file=sys.stderr)


def idb_python() -> str:
    """The interpreter in the first line of the `idb` on PATH, so that it follows an upgrade."""
    path = shutil.which("idb")
    if not path:
        raise Unavailable("no idb on PATH")
    with open(path, "rb") as script:
        line = script.readline(1024).decode("utf-8", "replace")
    words = line[2:].split() if line.startswith("#!") else []
    if (len(words) != 1 or not os.path.isabs(words[0])
            or not os.path.basename(words[0]).startswith("python")
            or not os.access(words[0], os.X_OK)):
        raise Unavailable(f"{path} does not name a Python that runs it")
    return words[0]


class Helper:
    """The calling side: requests and replies are lines of JSON on the helper's pipes."""

    def __init__(self, udid: str, deadline: float | None):
        quiet = None if os.environ.get("SIM_IDB_CLIENT") == "debug" else subprocess.DEVNULL
        self.buffer = b""
        self.last_id = 0
        # -I: PYTHONPATH and this folder hold the scripts' modules, not idb's.
        self.process = subprocess.Popen(
            [idb_python(), "-I", os.path.abspath(__file__), udid],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=quiet, bufsize=0)
        try:
            ready = self._read(time.monotonic() + START_LIMIT if deadline is None else deadline)
        except subprocess.TimeoutExpired:
            self.stop()
            if deadline is None:
                raise Unavailable("the helper did not connect in time") from None
            raise
        except Lost:
            self.stop()
            raise Unavailable("the helper could not start or connect") from None
        if ready.get("ready") is not True:
            self.stop()
            raise Unavailable(ready.get("error", "unexpected reply"))

    def _read(self, deadline: float | None) -> dict:
        while b"\n" not in self.buffer:
            left = None if deadline is None else deadline - time.monotonic()
            if left is not None and left <= 0:
                raise subprocess.TimeoutExpired("idb", 0)
            if not select.select([self.process.stdout], [], [], left)[0]:
                continue
            data = os.read(self.process.stdout.fileno(), 1 << 20)
            if not data:
                raise Lost("the helper stopped")
            self.buffer += data
        line, self.buffer = self.buffer.split(b"\n", 1)
        try:
            reply = json.loads(line)
        except ValueError:
            reply = None
        if not isinstance(reply, dict):
            raise Lost("unreadable reply")
        return reply

    def call(self, requests: list[dict], deadline: float | None) -> list[dict]:
        """Send the requests together and return their replies in the same order."""
        first = self.last_id + 1
        self.last_id += len(requests)
        lines = [json.dumps({**request, "id": first + i}) + "\n" for i, request in enumerate(requests)]
        try:
            self.process.stdin.write("".join(lines).encode())
        except OSError:
            # A pipe that nobody reads takes none of it.
            raise Unavailable("the helper is gone") from None
        replies: dict[int, dict] = {}
        while len(replies) < len(requests):
            reply = self._read(deadline)
            replies[reply.get("id")] = reply
        try:
            return [replies[first + i] for i in range(len(requests))]
        except KeyError:
            raise Lost("a reply to another request") from None

    def stop(self) -> None:
        """End the helper now, so that nothing it still holds reaches the device later.

        Closing its input makes it cancel its work and drop idb's state file lock, which a
        kill would leave behind. The kill is for one that hangs.
        """
        self.process.stdin.close()
        try:
            self.process.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        self.process.stdout.close()


_helpers: dict[str, Helper | None] = {}


def _call(udid: str | None, requests: list[dict], deadline: float | None) -> list[dict]:
    """Raises Unavailable, Lost or subprocess.TimeoutExpired. After any of them, the rest of
    the script uses the `idb` command."""
    # Without a udid, idb itself picks the target. Any other text is for idb to refuse.
    if os.environ.get("SIM_IDB_CLIENT") == "cli" or not udid or not UDID.fullmatch(udid):
        raise Unavailable("not used for this call")
    if udid not in _helpers:
        _helpers[udid] = None
        try:
            _helpers[udid] = Helper(udid, deadline)
        except (OSError, ValueError) as error:
            raise Unavailable(f"cannot start the helper: {error}") from error
    helper = _helpers[udid]
    if helper is None:
        raise Unavailable("the helper failed earlier")
    try:
        return helper.call(requests, deadline)
    except BaseException:
        _helpers[udid] = None
        helper.stop()
        raise


def _reads(udid: str | None, requests: list[dict], deadline: float | None) -> list[str | None]:
    try:
        replies = _call(udid, requests, deadline)
    except (Unavailable, Lost) as error:
        debug(f"reading with the idb command: {error}")
        return [None] * len(requests)
    for reply in replies:
        if "json" not in reply:
            debug(f"reading again with the idb command: {reply.get('error')}")
    return [reply.get("json") for reply in replies]


def describe_all(udid: str | None, nested: bool, deadline: float | None = None) -> str | None:
    """What `idb ui describe-all --json` prints, or None to use that command."""
    return _reads(udid, [{"op": "describe-all", "nested": nested}], deadline)[0]


def describe_points(udid: str | None, points: list[tuple[int, int]],
                    deadline: float | None = None) -> list[str | None]:
    """What `idb ui describe-point` prints for each point, or None to use that command for it."""
    return _reads(udid, [{"op": "describe-point", "x": x, "y": y} for x, y in points], deadline)


def tap(udid: str | None, x: int, y: int, deadline: float | None = None) -> bool | None:
    """True for a tap sent, False for one that failed, None for one never sent.

    Only None may be followed by `idb ui tap`: after a failure the tap may have landed.
    """
    try:
        reply = _call(udid, [{"op": "tap", "x": x, "y": y}], deadline)[0]
    except Unavailable as error:
        debug(f"tapping with the idb command: {error}")
        return None
    except Lost as error:
        debug(f"the tap failed: {error}")
        return False
    if reply.get("ok") is not True:
        debug(f"the tap failed: {reply.get('error')}")
        return False
    return True


# --- The helper's side: runs under idb's Python -------------------------------------------


async def _serve(udid: str, source, reply) -> None:
    import asyncio
    import inspect

    # Everything used from idb is looked up here, before "ready", so a version that moved
    # or changed it sends the caller to the `idb` command with nothing sent.
    from idb.common.types import (
        AccessibilityInfoOptions,
        AccessibilityPoint,
        IdbException,
    )
    from idb.grpc.client import Client
    from idb.grpc.management import ClientManager

    inspect.signature(Client.accessibility_info).bind(None, target=None, options=None)
    inspect.signature(Client.tap).bind(None, x=1, y=1)
    if not all(map(inspect.iscoroutinefunction, (Client.accessibility_info, Client.tap))):
        raise TypeError("idb's client methods are not coroutines")
    options = {nested: AccessibilityInfoOptions(nested=nested) for nested in (False, True)}
    AccessibilityPoint(x=1, y=1)
    # Python 3.11 or later. An older one has to fail here: after "ready", a tap counts as sent.
    task_group = asyncio.TaskGroup

    limit = asyncio.Semaphore(MAX_CONCURRENT)

    async def answer(client, request) -> None:
        result = {"id": request["id"]}
        try:
            async with limit:
                if request["op"] == "tap":
                    await client.tap(x=request["x"], y=request["y"])
                    result["ok"] = True
                else:
                    target, nested = None, request.get("nested", False)
                    if request["op"] == "describe-point":
                        target = AccessibilityPoint(x=request["x"], y=request["y"])
                    info = await client.accessibility_info(target=target, options=options[nested])
                    if not isinstance(info.json, str):
                        raise TypeError("idb's answer is not text")
                    result["json"] = info.json
        except Exception as error:
            result["error"] = f"{type(error).__name__}: {error}"
        reply(result)

    async def work(client) -> None:
        reply({"ready": True})
        async with task_group() as tasks:
            while line := await lines.get():
                tasks.create_task(answer(client, json.loads(line)))

    async def session() -> None:
        # As the command does: use the companion in idb's state file, else start one. The
        # command's module, which knows where the companion is, loads slowly, so only then.
        try:
            async with ClientManager(companion_path=None).from_udid(udid=udid) as client:
                return await work(client)
        except IdbException:
            from idb.cli.command_tree import get_default_companion_path
        manager = ClientManager(companion_path=get_default_companion_path())
        async with manager.from_udid(udid=udid) as client:
            await work(client)

    lines: asyncio.Queue = asyncio.Queue()
    # A describe-all request is short; the limit only has to hold one line.
    stream = asyncio.StreamReader()
    await asyncio.get_running_loop().connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(stream), source)
    running = asyncio.create_task(session())

    async def listen() -> None:
        while line := await stream.readline():
            lines.put_nowait(line)
        # The script ended or gave up. Cancelling lets idb remove its lock file.
        running.cancel()

    listening = asyncio.create_task(listen())
    try:
        await running
    except asyncio.CancelledError:
        pass
    finally:
        listening.cancel()


def _helper_main(udid: str) -> None:
    import asyncio

    # idb and what it loads may print. Keep the pipes for the protocol alone.
    source, sink = os.fdopen(os.dup(0), "rb"), os.fdopen(os.dup(1), "w", encoding="utf-8")
    null = os.open(os.devnull, os.O_RDONLY)
    os.dup2(null, 0)
    os.dup2(2, 1)
    # The `idb` command does this too, for the files in /tmp/idb.
    os.umask(0)

    def reply(message: dict) -> None:
        sink.write(json.dumps(message) + "\n")
        sink.flush()

    try:
        asyncio.run(_serve(udid, source, reply))
    except BrokenPipeError:
        pass
    except Exception as error:
        # Before "ready" this is why the caller uses the command. After it, it has no id,
        # so the caller takes the helper for lost.
        reply({"error": f"{type(error).__name__}: {error}"})


if __name__ == "__main__":
    _helper_main(sys.argv[1])
