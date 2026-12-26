"""Process ownership for standalone test runners. Never run inside a shared worker."""

from __future__ import annotations

import ctypes
import os
import shutil
import signal
import socket
import subprocess
import sys
import time
import traceback
import unittest
from collections.abc import Iterator, Sequence
from contextlib import contextmanager
from pathlib import Path
from types import FrameType

SIGNALS = (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)
_pending = 0
_depth = 0


def _interrupt(signum: int, frame: FrameType | None) -> None:
    global _pending
    if not _pending:
        _pending = signum
        if not _depth:
            raise KeyboardInterrupt


@contextmanager
def protected() -> Iterator[None]:
    """Defer cancellation across spawn/registration and teardown, without masking children."""
    global _depth
    _depth += 1
    try:
        yield
    finally:
        _depth -= 1
    if not _depth and _pending and sys.exc_info()[0] is None:
        raise KeyboardInterrupt


@contextmanager
def supervise() -> Iterator[None]:
    """A standalone runner owns all its children, including detached Linux sessions."""
    if sys.platform.startswith("linux"):
        # PR_SET_CHILD_SUBREAPER makes orphaned grandchildren ours to wait for.
        if ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0):
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code))
    for sig in SIGNALS:
        signal.signal(sig, _interrupt)
    try:
        yield
    finally:
        if _pending:
            error = sys.exc_info()[1]
            if isinstance(error, Exception):
                traceback.print_exc()
            raise SystemExit(128 + _pending)


def stop(child: subprocess.Popen) -> None:
    """Stop a start_new_session child while its unreaped leader pins the group ID."""
    if child.poll() is not None:
        return
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            pass
        try:
            child.wait(timeout=3)
            return
        except subprocess.TimeoutExpired:
            continue
    raise AssertionError(f"Could not stop fixture process group {child.pid}")


def run(
    argv: Sequence[str | os.PathLike], *, timeout: float, **options
) -> subprocess.CompletedProcess:
    """subprocess.run without input for a fixture command, which ends its group at the limit.

    subprocess.run ends only the command itself then. A `ds` that it started goes on,
    and once the fixture's folder is gone, tmux falls back to the user's own server.
    discard() ends what left the group.
    """
    child = None
    try:
        with protected():
            child = subprocess.Popen(
                argv,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                start_new_session=True,
                **options,
            )
        stdout, stderr = child.communicate(timeout=timeout)
    except BaseException:
        if child is not None and child.returncode is None:
            # The group exists for as long as its leader is not reaped. SIGKILL,
            # because a trap could still open a session.
            os.killpg(child.pid, signal.SIGKILL)
            # Ends when the last process that holds the output has ended.
            child.communicate(timeout=3)
        raise
    return subprocess.CompletedProcess(child.args, child.returncode, stdout, stderr)


def _table() -> dict[int, tuple[int, str]]:
    """Read parent edges and start times together, without inspecting command lines."""
    if sys.platform.startswith("linux"):
        # On a busy machine ps can take longer than any sensible limit.
        table = {}
        for name in filter(str.isdigit, os.listdir("/proc")):
            try:
                fields = Path("/proc", name, "stat").read_bytes().rsplit(b")", 1)[1].split()
            except OSError:
                continue
            table[int(name)] = (int(fields[1]), fields[19].decode())
        return table
    with subprocess.Popen(
        ["/bin/ps", "-axo", "pid=,ppid=,lstart="],
        env={"LC_ALL": "C"},
        stdout=subprocess.PIPE,
        text=True,
    ) as ps:
        try:
            output, _ = ps.communicate(timeout=3)
        except subprocess.TimeoutExpired:
            ps.kill()
            raise
        if ps.returncode:
            raise RuntimeError(f"ps exited {ps.returncode}")
        return {
            int(pid): (int(ppid), start)
            for pid, ppid, start in (row.split(None, 2) for row in output.splitlines())
            if int(pid) != ps.pid
        }


def descendants(exclude: int | None = None) -> dict[int, str]:
    """Capture login descendants before disconnecting clients on systems without adoption."""
    if sys.platform.startswith("linux"):
        return {}
    table = _table()
    parents = {os.getpid()}
    owned = {}
    while parents:
        parents = {pid for pid, (ppid, _) in table.items() if ppid in parents and pid != exclude}
        owned.update({pid: table[pid][1] for pid in parents})
    return owned


def reap(owned: dict[int, str] | None = None, *, exclude: int | None = None) -> None:
    """Drain adopted children after their Popen handles, optionally reserving tmux."""
    owned = owned or {}
    direct = set()
    for sig in (signal.SIGTERM, signal.SIGKILL):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            if exclude is None:
                try:
                    if os.waitpid(-1, os.WNOHANG)[0]:
                        continue
                except ChildProcessError:
                    if not owned:
                        return
            table = _table()
            owned = {
                pid: start for pid, start in owned.items() if table.get(pid, (0, ""))[1] == start
            }
            # A child may have created a new session or outlived its group leader.
            direct = {
                p for p, (parent, _) in table.items() if parent == os.getpid() and p != exclude
            }
            if exclude is not None and not direct and not owned:
                return
            for pid in direct | owned.keys():
                try:
                    if pid in direct and os.waitpid(pid, os.WNOHANG)[0]:
                        continue
                    if pid not in direct and _table().get(pid, (0, ""))[1] != owned[pid]:
                        continue
                    os.kill(pid, sig)
                except (ChildProcessError, ProcessLookupError):
                    pass
            time.sleep(0.03)
    raise AssertionError(f"Surviving fixture PIDs: {sorted(direct | owned.keys())}")


@protected()
def discard(folder: str) -> None:
    """End every process of a fixture, then delete its folder.

    One step on purpose: when a process cannot be ended, the folder has to stay.
    Without it, tmux falls back to the user's own server, and a ds that still runs
    would open its session there.
    """
    reap()
    shutil.rmtree(folder)


@protected()
def stop_tmux(binary: str, path: Path) -> None:
    """An empty server can fail has-session while still accepting connections."""
    if not path.exists():
        return
    subprocess.run(
        [binary, "-S", path, "-f", "/dev/null", "kill-server"],
        capture_output=True,
        check=False,
        timeout=3,
    )
    wait_closed(path)


def wait_closed(path: Path) -> None:
    """Remove a fixture socket only after its listener is gone."""
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        with socket.socket(socket.AF_UNIX) as probe:
            probe.settimeout(0.2)
            try:
                probe.connect(str(path))
            except (FileNotFoundError, ConnectionRefusedError):
                path.unlink(missing_ok=True)
                return
        time.sleep(0.03)
    raise AssertionError(f"Server still answers on {path}")


class FixtureCase(unittest.TestCase):
    """unittest propagates KeyboardInterrupt without calling registered cleanups."""

    @protected()
    def doCleanups(self) -> bool:
        """Also defer the first signal when it arrives during ordinary cleanup."""
        return super().doCleanups()

    def run(self, result: unittest.TestResult | None = None) -> unittest.TestResult:
        try:
            return super().run(result)
        except KeyboardInterrupt:
            self.doCleanups()
            raise


def run_tests() -> None:
    """Run a standalone unittest module with signal handling and a final child check."""
    with supervise():
        try:
            unittest.main()
        finally:
            with protected():
                reap()


if __name__ == "__main__":
    # The shell harness registers the same short, private sockets.
    with supervise():
        stop_tmux(sys.argv[1], Path(sys.argv[2]))
