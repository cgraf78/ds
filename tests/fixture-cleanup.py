"""Exercise teardown in a separate interpreter, including real signal delivery."""

from __future__ import annotations

import os
import runpy
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import clean_env  # noqa: F401
import fixture_processes
from fixture_processes import discard, protected, run, run_tests, stop

E2E = runpy.run_path(str(Path(__file__).with_name("agent-link-e2e.py")))


def exercise(fixture, sshd: str) -> None:
    """A login already in flight may reach new-session during shutdown."""
    report = Path(sys.argv[2])
    (report / "root").write_text(str(fixture.root))
    fixture.setup()
    agent, process = fixture.agent("test")
    (report / "agent").write_text(str(process.pid))
    if sys.argv[1] == "partial":
        raise SystemExit(42)
    fixture.start_sshd(sshd)
    fixture.interactive(agent)
    if not E2E["wait_for"](lambda: fixture.tmux("list-clients")):
        raise AssertionError("no attached client")
    if not fixture.socket.samefile(fixture.tmux("display-message", "-p", "#{socket_path}")):
        raise AssertionError("wrong tmux socket")
    (report / "server").write_text(fixture.tmux("display-message", "-p", "#{pid}"))
    if sys.argv[1] == "late":
        # Release the last creator exactly when the fixture stops its children.
        child = fixture.spawn(
            [
                "sh",
                "-c",
                """trap 'ds :late --no-attach && touch "$1/created"; exit' TERM
            touch "$HOME/ready"
            while :; do sleep 1; done""",
                "sh",
                report,
            ]
        )
        (report / "creator").write_text(str(child.pid))
        if not E2E["wait_for"]((fixture.home / "ready").exists):
            raise AssertionError("creator did not start")
    else:
        os.kill(os.getpid(), int(sys.argv[1]))


def alive(pid: int) -> bool:
    """Check an observed process without sending it a signal."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def running(pid: int) -> bool:
    """Like alive, but a killed process that nobody has collected yet does not count."""
    state = subprocess.run(
        ["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True, check=False
    )
    return bool(state.stdout.strip()) and not state.stdout.strip().startswith("Z")


def run_child(argv: list[str], env: dict[str, str] | None = None) -> int:
    """Allow the runner's signal handlers to clean up even on timeout."""
    child = None
    try:
        with protected():
            child = subprocess.Popen(argv, start_new_session=True, env=env)
        return child.wait(timeout=45)
    finally:
        with protected():
            if child is not None:
                stop(child)


class Cleanup(unittest.TestCase):
    """Check externally visible resources after the actual runner exits."""

    def check_exit(self, case: str, status: int) -> None:
        with tempfile.TemporaryDirectory() as directory:
            report = Path(directory)
            rc = run_child([sys.executable, __file__, case, directory])
            if rc == 0 and not (report / "root").exists():
                self.skipTest("agent-link prerequisites unavailable")
            self.assertEqual(rc, status)
            if case == "late":
                self.assertTrue((report / "created").exists(), "tmux stopped before creator")
            root = Path((report / "root").read_text())
            sock = root / "tmux.sock"
            self.assertFalse(sock.exists(), f"leftover socket {sock}")
            self.assertFalse(root.exists(), f"leftover fixture {root}")
            for name in ("server", "agent", "creator"):
                if (report / name).exists():
                    pid = int((report / name).read_text())
                    self.assertFalse(alive(pid), f"leftover {name} {pid}")

    def test_delayed_creation(self) -> None:
        self.check_exit("late", 0)

    def test_partial_startup(self) -> None:
        self.check_exit("partial", 42)

    @unittest.skipUnless(shutil.which("tmux"), "tmux unavailable")
    def test_shell_signal_removes_socket_directory(self) -> None:
        """Successful cleanup in an EXIT trap must not inherit TERM's exit code."""
        with tempfile.TemporaryDirectory() as directory:
            rc = run_child(
                [
                    "bash",
                    "-c",
                    """set -eu
                    . "$1"
                    _test_tmux_socket "$(command -v tmux)" test
                    echo "$TEST_SOCKET_DIR" >"$HOME/socket-dir"
                    "$TEST_TMUX" -S "$TEST_TMUX_SOCKET" -f /dev/null new-session -d 'exec cat'
                    kill -TERM "$$"
                    """,
                    "bash",
                    str(Path(__file__).with_name("test-helpers.sh")),
                ],
                env={
                    "HOME": directory,
                    "PATH": os.environ["PATH"],
                    "TMPDIR": directory,
                    "TMUX_TMPDIR": "/dev/null",
                },
            )
            self.assertEqual(rc, 143)
            self.assertFalse(Path((Path(directory) / "socket-dir").read_text().strip()).exists())
            self.assertEqual(list(Path(directory).glob("ds-test-suite.*")), [])

    def test_command_at_its_limit_leaves_nothing(self) -> None:
        """A `ds` that outlived its fixture's folder would open a session for the user."""
        with tempfile.TemporaryDirectory() as directory:
            report = Path(directory) / "pid"
            # The inner shell, like a slow ds, survives the end of the command
            # that started it, and even a request to stop.
            inner = """trap '' TERM; echo "$$" >"$1.new"; mv "$1.new" "$1"
while :; do sleep 0.1; done"""
            outer = 'sh -c "$1" inner "$2" & wait'
            with self.assertRaises(subprocess.TimeoutExpired):
                run(["sh", "-c", outer, "outer", inner, report], timeout=1)
            pid = int(report.read_text())
            self.addCleanup(lambda: running(pid) and os.kill(pid, signal.SIGKILL))
            self.assertTrue(E2E["wait_for"](lambda: not running(pid), 5), f"process {pid} lives on")

    @unittest.skipUnless(sys.platform.startswith("linux"), "needs adopted children")
    def test_detached_process_ends_before_its_folder(self) -> None:
        """A helper that gave a ds its own process group keeps it from the limit's kill."""
        directory = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, directory, ignore_errors=True)
        report = Path(directory) / "pid"
        inner = """echo "$$" >"$1.new"; mv "$1.new" "$1"; exec sleep 60"""
        outer = """import subprocess, sys
subprocess.Popen(["sh", "-c", *sys.argv[1:]], start_new_session=True).wait()"""
        with self.assertRaises(subprocess.TimeoutExpired):
            run([sys.executable, "-c", outer, inner, "inner", report], timeout=1)
        pid = int(report.read_text())
        self.addCleanup(lambda: running(pid) and os.kill(pid, signal.SIGKILL))
        self.assertTrue(running(pid), "the case needs a process that the kill missed")
        # The folder stays while anything could still run in it.
        with mock.patch.object(fixture_processes, "reap", side_effect=AssertionError):
            self.assertRaises(AssertionError, discard, directory)
        self.assertTrue(report.exists(), "the folder went before its process")
        discard(directory)
        self.assertFalse(running(pid), f"process {pid} lives on")
        self.assertFalse(report.exists(), "the folder is still there")

    def test_term(self) -> None:
        self.check_exit(str(int(signal.SIGTERM)), 143)

    def test_interrupt(self) -> None:
        self.check_exit(str(int(signal.SIGINT)), 130)

    def test_hangup(self) -> None:
        self.check_exit(str(int(signal.SIGHUP)), 129)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] in ("late", "partial", "15", "2", "1"):
        sys.exit(E2E["main"](exercise))
    run_tests()
