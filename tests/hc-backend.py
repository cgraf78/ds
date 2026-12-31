"""Exercise Core routing against disposable Unix RPC listeners."""

from __future__ import annotations

import ctypes
import errno
import importlib.util
import json
import os
import pty
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import clean_env  # noqa: F401

DS = Path(__file__).resolve().parents[1] / "bin/ds"
TOOLS = "/usr/bin:/bin"
HELPER = DS.parent.parent / "lib/hc-sessions.py"
SPEC = importlib.util.spec_from_file_location("hc_sessions", HELPER)
hc_sessions = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(hc_sessions)


class Core:
    """A named core fixture with the same identity and socket files as Core."""

    def __init__(
        self,
        home: Path,
        name: str,
        core_id: str | None = None,
        stall=False,
        *,
        version="0.1.22",
        pid=None,
        restart_ack=True,
        after_restart=None,
        generation=1,
        advertised_restart=True,
        reopen=False,
    ):
        self.state = home / ".local/state/herdr-core" / name
        self.state.mkdir(parents=True, exist_ok=reopen)
        self.endpoint = home / f"{name}.sock"
        self.identity = core_id or name
        self.stall = stall
        self.version = version
        self.pid = os.getpid() if pid is None else pid
        self.restart_ack = restart_ack
        self.after_restart = after_restart
        self.generation = generation
        self.advertised_restart = advertised_restart
        (self.state / "core.json").write_text(json.dumps({"id": name}))
        (self.state / "core.lock").write_text(str(self.endpoint))
        self.methods: list[str] = []
        self.listener = socket.socket(socket.AF_UNIX)
        self.listener.bind(str(self.endpoint))
        self.listener.listen()
        self.listener.settimeout(0.1)
        self.closed = threading.Event()
        self.worker = threading.Thread(target=self.serve)
        self.worker.start()

    def serve(self):
        """Answer line RPCs and end the listener on stop or a planned restart."""
        while not self.closed.is_set():
            try:
                connection, _ = self.listener.accept()
            except TimeoutError:
                continue
            except OSError:
                break
            with connection, connection.makefile("rb") as reader:
                connection.settimeout(1)
                try:
                    while line := reader.readline():
                        request = json.loads(line)
                        method = request["method"]
                        self.methods.append(method)
                        if method == "hello":
                            if self.stall:
                                self.closed.wait(2)
                            data = {
                                "core": {"id": self.identity, "name": "hostname"},
                                "version": self.version,
                                "generation": self.generation,
                                "methods": ["server.restart"] if self.advertised_restart else [],
                            }
                        elif method == "server.status":
                            data = {
                                "core": {"id": self.identity},
                                "version": self.version,
                                "pid": self.pid,
                            }
                        elif method == "terminal.get":
                            data = {
                                "address": request["params"]["terminal"],
                                "pid": os.getpid(),
                                "state": "live",
                            }
                        elif method == "server.stop":
                            data = {"stopped": True}
                        elif method == "server.restart":
                            data = {"stopped": self.restart_ack}
                        else:
                            raise AssertionError(method)
                        reply = {"jsonrpc": "2.0", "id": request["id"], "result": data}
                        if method != "server.restart" or self.restart_ack is not None:
                            connection.sendall(json.dumps(reply).encode() + b"\n")
                        if method in ("server.stop", "server.restart"):
                            if method == "server.restart" and self.after_restart:
                                self.after_restart()
                            self.closed.set()
                            self.listener.close()
                            break
                except (TimeoutError, BrokenPipeError, ConnectionResetError):
                    pass

    def close(self):
        """End only the fixture's listener and join its thread."""
        self.closed.set()
        self.listener.close()
        self.worker.join(timeout=2)


class CoreBackend(unittest.TestCase):
    def setUp(self):
        self.home = Path(tempfile.mkdtemp(prefix="dshc-", dir="/tmp"))
        self.addCleanup(shutil.rmtree, self.home)
        self.bin = self.home / "bin"
        self.bin.mkdir()
        # The host supplies Bash 4+ and Python 3. Preserve those exact tools
        # on macOS too, where the system Bash is 3.2.
        bash = shutil.which("bash")
        (self.bin / "bash").symlink_to(bash)
        (self.bin / "python3").symlink_to(sys.executable)
        self.env = {
            "HOME": str(self.home),
            "PATH": f"{self.bin}:{TOOLS}",
            "SHELL": bash,
            "DS_SHELL_NAME": "bash",
            "DS_AGENT_LINK": "off",
            "TERM": "xterm",
            # Without it, a tmux that a stand-in misses is the server of whoever runs this.
            "TMUX_TMPDIR": "/dev/null",
        }
        self.stub("hc", '#!/bin/sh\necho "$*" >>"$HOME/hc.log"\nexit 1\n')
        self.stub(
            "hc-tui",
            '#!/bin/sh\nprintf "%s\\n" "$HC_SESSION" "$HC_SOCKET" "$*" >"$HOME/tui.log"\n',
        )

    def stub(self, name: str, source: str):
        file = self.bin / name
        file.write_text(source)
        file.chmod(0o700)

    def core(self, name: str, core_id: str | None = None, stall=False, **options) -> Core:
        fixture = Core(self.home, name, core_id, stall, **options)
        self.addCleanup(fixture.close)
        return fixture

    def ds(self, *args: str, **env: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [DS, *args],
            env={**self.env, **env},
            capture_output=True,
            text=True,
            timeout=10,
        )

    def test_list_ignores_stopped_and_wrong_core_identity(self):
        alpha = self.core("alpha")
        self.core("mismatch", "other-id")
        stopped = self.core("stopped")
        stopped.close()
        result = self.ds("--mux", "hc", "-l")
        self.assertEqual((result.returncode, result.stdout), (0, "alpha\n"))
        self.assertEqual(alpha.methods, ["hello"])
        self.assertFalse((self.home / "hc.log").exists())
        # The existing state points to an alternate reachable socket with
        # the wrong identity. An ordinary attach must not start another core.
        result = self.ds("--mux", "hc", ":mismatch", "--no-attach")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.home / "hc.log").exists())

    def test_literal_and_kill_do_not_start_core(self):
        alpha = self.core("alpha")
        beta = self.core("beta")
        result = self.ds("--mux", "hc", "--target", "alpha", HC_SOCKET=str(beta.endpoint))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            (self.home / "tui.log").read_text().splitlines(),
            ["alpha", str(alpha.endpoint), "--session alpha"],
        )
        for action in (("--target", "absent"), ("-k", ":absent")):
            self.assertNotEqual(self.ds("--mux", "hc", *action).returncode, 0)
        self.assertEqual(self.ds("--mux", "hc", "-k", ":alpha").returncode, 0)
        self.assertIn("server.stop", alpha.methods)
        self.assertNotIn("server.stop", beta.methods)
        self.assertFalse((self.home / "hc.log").exists())

    def test_inventory_has_an_aggregate_deadline(self):
        for name in range(6):
            self.core(f"stall-{name}", stall=True)
        started = time.monotonic()
        result = self.ds("--mux", "hc", "-l")
        self.assertLess(time.monotonic() - started, 3)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("inventory timed out", result.stderr)

    def test_current_core_validates_ancestry_and_beats_legacy_marker(self):
        alpha = self.core("alpha")
        env = {
            "HC_SESSION": "alpha",
            "HC_TERMINAL_ID": "t1b",
            "HC_TERMINAL_SOCKET": str(alpha.endpoint),
            "HERDR_ENV": "1",
            "HERDR_PANE_ID": "fake",
            "DOTFILES_MUX": "herdr",
            "TERM_PROGRAM": "ghostty",
        }
        self.assertEqual(self.ds(":alpha", **env).returncode, 0)
        self.assertNotEqual(self.ds(":other", **env).returncode, 0)
        self.assertEqual(self.ds("-k", **env).returncode, 0)
        self.assertIn("server.stop", alpha.methods)

    def test_leaked_core_vars_and_inner_mux(self):
        alpha = self.core("alpha")
        env = {
            "HC_SESSION": "alpha",
            "HC_TERMINAL_ID": "t1",
            "HC_TERMINAL_SOCKET": "/tmp/missing.sock",
            "HERDR_ENV": "1",
            "HERDR_PANE_ID": "fake",
            "DOTFILES_MUX": "tmux",
        }
        for program, choice in (
            ("ghostty", "hc"),
            ("herdr", "herdr"),
            ("tmux", "tmux"),
            ("WezTerm", "tmux"),
        ):
            with self.subTest(program=program):
                result = subprocess.run(
                    ["bash", "-c", 'DS_SOURCED=1 source "$1"; _choose_mux ""', "bash", DS],
                    env={**self.env, **env, "TERM_PROGRAM": program, "TMUX": "/tmp/fake,1,0"},
                    capture_output=True,
                    text=True,
                    timeout=5,
                )
                self.assertEqual(result.stdout.strip(), choice)
        result = self.ds("-k", ":alpha", **env, TERM_PROGRAM="ghostty")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("server.stop", alpha.methods)
        result = self.ds(
            "--mux", "hc", "--target", "alpha", "--no-attach", **env, TERM_PROGRAM="ghostty"
        )
        self.assertEqual(result.returncode, 0)

    def test_default_core_and_missing_backend_do_not_fall_back(self):
        self.core("alpha")
        self.assertEqual(self.ds("-l", DOTFILES_MUX="hc").stdout, "alpha\n")
        result = self.ds("--mux", "hc", "--killall")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("tmux-only", result.stderr)

    def maintenance_binary(self, version="0.1.23") -> Path:
        """Supply a version-only CLI; any native start is unexpected by default."""
        self.stub(
            "hc",
            f'#!/bin/sh\n[ "$*" = --version ] && {{ echo "hc {version}"; exit 0; }}\n'
            'echo "$*" >>"$HOME/hc.log"\nexit 1\n',
        )
        return self.bin / "hc"

    def restart_session(self, fixture: Core, binary: Path, version="0.1.23", **options):
        hc_sessions.restart_session(
            fixture.state, binary, version, hc_sessions.executable_identity(binary), **options
        )

    def test_restart_older_skips_current_ahead_forks_inactive_and_other_installations(self):
        binary = self.maintenance_binary()
        same = self.core("same", version="0.1.23")
        ahead = self.core("ahead", version="0.1.100")
        fork = self.core("fork", version="0.1.20-fork")
        other = self.core("other")
        stale = self.core("stale")
        stale.close()
        result = self.ds("--mux", "hc", "--restart-older", str(binary), HC_SESSION="irrelevant")
        self.assertEqual((result.returncode, result.stdout), (0, ""), result.stderr)
        for core in (same, ahead, fork):
            self.assertEqual(core.methods, ["hello"])
        self.assertEqual(other.methods, ["hello", "server.status"])
        self.assertEqual(stale.methods, [])
        self.assertFalse((self.home / "hc.log").exists())

    def test_restart_older_rejects_remote_and_other_actions(self):
        core = self.core("active")
        binary = str(self.maintenance_binary())
        for args in (
            ("--restart-older", binary),
            ("--mux", "tmux", "--restart-older", binary),
            ("--mux", "hc", "--restart-older", "relative"),
            ("--mux", "hc", "--restart-older", binary, "remote"),
            ("--mux", "hc", "--restart-older", binary, ":active"),
            ("--mux", "hc", "--restart-older", binary, "--target", "active"),
            ("--mux", "hc", "--restart-older", binary, "-k"),
            ("--switch-channel",),
            ("--mux", "hc", "--switch-channel", "-k"),
            ("--mux", "hc", "--switch-channel", "--restart-older", binary, "remote"),
        ):
            with self.subTest(args=args):
                self.assertNotEqual(self.ds(*args).returncode, 0)
        self.assertEqual(core.methods, [])

    def test_release_version_only_accepts_known_channels(self):
        for version, key in (
            ("0.1.23", ((0, 1, 23), 0)),
            ("0.1.23-followcat.1", ((0, 1, 23), 1)),
            ("2.10.100-followcat.10", ((2, 10, 100), 10)),
            ("0.1.23+followcat.2", ((0, 1, 23), 2)),
            ("2.10.100+followcat.10.local", ((2, 10, 100), 10)),
        ):
            with self.subTest(version=version):
                self.assertEqual(hc_sessions.release_version(version), key)
                self.assertEqual(hc_sessions.release_of(self.maintenance_binary(version)), version)
        for malformed in (
            "0.1.23-fork",
            "0.1.23-followcat.0",
            "0.1.23-followcat.01",
            "0.1.23-followcat.-1",
            "0.1.23-followcat.1-extra",
            "0.1.23+followcat.0",
            "0.1.23+followcat.01",
            "0.1.23+followcat.1-extra",
            "0.1.23+followcat.1.local.extra",
            "0.1.23+followcat.1.other",
            "0.1.23-followcat.1.local",
            "0.1.23+followcat.0.local",
            "0.1.23+followcat.01.local",
            "0.1.23+local",
            "0.1",
            "v0.1.23",
            "0.1.23.1",
        ):
            with self.subTest(malformed=malformed):
                self.assertIsNone(hc_sessions.release_version(malformed))
                with self.assertRaisesRegex(ValueError, "official or followcat release version"):
                    hc_sessions.release_of(self.maintenance_binary(malformed))

    def test_restart_older_skips_unchanged_older_or_unselected_channels(self):
        for index, (current, desired, switch) in enumerate(
            (
                ("0.1.23", "0.1.23", True),
                ("0.1.23", "0.1.22", True),
                ("0.1.23-followcat.10", "0.1.23-followcat.10", False),
                ("0.1.23-followcat.10", "0.1.23-followcat.2", True),
                ("0.1.24-followcat.1", "0.1.23-followcat.10", False),
                ("0.1.23", "0.1.23-followcat.1", False),
                ("0.1.23", "0.1.24-followcat.1", False),
                ("0.1.23-followcat.1", "0.1.23", False),
                ("0.1.23-followcat.1", "0.1.24", False),
                ("0.1.23-unknown.1", "0.1.24-followcat.1", True),
                ("0.1.23+followcat.2", "0.1.23-followcat.2", True),
                ("0.1.23+followcat.2", "0.1.23-followcat.10", False),
                ("0.1.23+followcat.2", "0.1.23+followcat.2", True),
                ("0.1.23+followcat.2.local", "0.1.23+followcat.2.local", True),
                ("0.1.23+followcat.10.local", "0.1.23+followcat.2.local", True),
                ("0.1.24+followcat.1.local", "0.1.23+followcat.10.local", True),
                ("0.1.23+followcat.10", "0.1.23+followcat.2", True),
                ("0.1.23-followcat.2", "0.1.23+followcat.1", True),
                ("0.1.23+followcat.2.local", "0.1.23+followcat.2", False),
                ("0.1.23+followcat.2", "0.1.23+followcat.2.local", False),
                ("0.1.23-followcat.2", "0.1.24+followcat.1.local", False),
                ("0.1.23+followcat.2.local", "0.1.24", False),
                ("0.1.23", "0.1.24+followcat.1.local", False),
            )
        ):
            with self.subTest(current=current, desired=desired, switch=switch):
                old = self.core(f"skip-{index}", version=current)
                binary = self.maintenance_binary(desired)
                with patch.object(hc_sessions, "start_replacement") as start:
                    self.restart_session(old, binary, desired, switch_channel=switch)
                start.assert_not_called()
                self.assertEqual(old.methods, ["hello"])

    def test_switch_channel_refuses_older_upstream_on_managed_core(self):
        for index, (current, desired) in enumerate(
            (
                ("0.1.24", "0.1.23-followcat.10"),
                ("0.1.24-followcat.1", "0.1.23"),
                ("0.1.24+followcat.1.local", "0.1.23+followcat.10"),
                ("0.1.24+followcat.1", "0.1.23+followcat.10.local"),
            )
        ):
            with self.subTest(current=current, desired=desired):
                old = self.core(f"downgrade-{index}", version=current)
                binary = self.maintenance_binary(desired)
                with (
                    patch.object(hc_sessions, "managed_process", return_value=True),
                    patch.object(hc_sessions, "start_replacement") as start,
                ):
                    with self.assertRaisesRegex(ValueError, "upstream version would decrease"):
                        self.restart_session(old, binary, desired, switch_channel=True)
                start.assert_not_called()
                self.assertEqual(old.methods, ["hello", "server.status"])

    def test_switch_fork_channel_refuses_lower_revision_at_equal_base(self):
        for index, (current, desired) in enumerate(
            (
                ("0.1.23+followcat.10.local", "0.1.23+followcat.2"),
                ("0.1.23-followcat.10", "0.1.23+followcat.2.local"),
            )
        ):
            with self.subTest(current=current, desired=desired):
                old = self.core(f"fork-downgrade-{index}", version=current)
                binary = self.maintenance_binary(desired)
                with (
                    patch.object(hc_sessions, "managed_process", return_value=True),
                    patch.object(hc_sessions, "start_replacement") as start,
                ):
                    with self.assertRaisesRegex(ValueError, "fork revision would decrease"):
                        self.restart_session(old, binary, desired, switch_channel=True)
                start.assert_not_called()
                self.assertEqual(old.methods, ["hello", "server.status"])

    def test_switch_fork_channel_refuses_losing_metadata_at_equal_base(self):
        for revision in (2, 10):
            desired = f"0.1.23-followcat.{revision}"
            with self.subTest(desired=desired):
                old = self.core(f"legacy-downgrade-{revision}", version="0.1.23+followcat.2.local")
                binary = self.maintenance_binary(desired)
                with (
                    patch.object(hc_sessions, "managed_process", return_value=True),
                    patch.object(hc_sessions, "start_replacement") as start,
                ):
                    with self.assertRaisesRegex(ValueError, "fork version format would regress"):
                        self.restart_session(old, binary, desired, switch_channel=True)
                start.assert_not_called()
                self.assertEqual(old.methods, ["hello", "server.status"])

    def test_switch_channel_only_checks_other_installation_without_restarting(self):
        old = self.core("other", version="0.1.24")
        binary = self.maintenance_binary("0.1.23-followcat.1")
        result = self.ds("--mux", "hc", "--restart-older", str(binary))
        self.assertEqual((result.returncode, result.stdout), (0, ""), result.stderr)
        self.assertEqual(old.methods, ["hello"])
        for options in (
            ("--mux", "hc", "--restart-older", str(binary), "--switch-channel"),
            ("--switch-channel", "--mux", "hc", "--restart-older", str(binary)),
        ):
            old.methods.clear()
            result = self.ds(*options)
            self.assertEqual((result.returncode, result.stdout), (0, ""), result.stderr)
            self.assertEqual(old.methods, ["hello", "server.status"])
            self.assertFalse((self.home / "hc.log").exists())

    def assert_restart(self, name, current, desired, switch):
        old = self.core(name, version=current, pid=101)
        binary = self.maintenance_binary(desired)
        replacement = []

        def start(path, state, endpoint):
            self.assertEqual((path, state, endpoint), (binary, old.state, old.endpoint))
            old.close()
            endpoint.unlink()
            replacement.append(self.core(name, version=desired, pid=102, reopen=True))

        with (
            patch.object(hc_sessions, "peer_pid", side_effect=[101, 102]),
            patch.object(hc_sessions, "managed_process", return_value=True) as managed,
            patch.object(hc_sessions, "start_replacement", side_effect=start),
        ):
            self.restart_session(old, binary, desired, switch_channel=switch)
        self.assertEqual(old.methods, ["hello", "server.status", "server.restart"])
        self.assertEqual(replacement[0].methods, ["hello", "server.status"])
        self.assertEqual(managed.call_args_list[0].args, (101, binary))
        self.assertEqual(managed.call_args_list[1].args, (102, binary))
        self.assertEqual(managed.call_args_list[1].kwargs, {"installed": True})

    def test_restart_older_verifies_same_connection_and_replacement(self):
        for index, (current, desired, switch) in enumerate(
            (
                ("0.1.9", "0.1.23", False),
                ("0.1.23-followcat.2", "0.1.23-followcat.10", False),
                ("0.1.23-followcat.10", "0.1.24-followcat.1", False),
                ("0.1.23", "0.1.23-followcat.1", True),
                ("0.1.23", "0.1.24-followcat.1", True),
                ("0.1.23-followcat.1", "0.1.23", True),
                ("0.1.23-followcat.10", "0.1.24", True),
                ("0.1.23-followcat.2", "0.1.23+followcat.2", False),
                ("0.1.23-followcat.2", "0.1.23+followcat.10", False),
                ("0.1.23+followcat.2", "0.1.23+followcat.10", False),
                ("0.1.23+followcat.2", "0.1.24-followcat.1", False),
                ("0.1.23+followcat.10.local", "0.1.24+followcat.1.local", False),
                ("0.1.23+followcat.2.local", "0.1.23+followcat.10.local", False),
                ("0.1.23-followcat.2", "0.1.23+followcat.2.local", True),
                ("0.1.23+followcat.2", "0.1.23+followcat.2.local", True),
                ("0.1.23+followcat.2.local", "0.1.23+followcat.2", True),
                ("0.1.23+followcat.2.local", "0.1.23+followcat.10", True),
                ("0.1.23+followcat.2", "0.1.23+followcat.10.local", True),
                ("0.1.23+followcat.10.local", "0.1.24+followcat.1", True),
                ("0.1.23+followcat.10.local", "0.1.24-followcat.1", True),
                ("0.1.23", "0.1.23+followcat.2.local", True),
                ("0.1.23+followcat.2.local", "0.1.23", True),
            )
        ):
            with self.subTest(current=current, desired=desired, switch=switch):
                self.assert_restart(f"active-{index}", current, desired, switch)

    def test_restart_older_refuses_claimed_pid_mismatch(self):
        old = self.core("active", pid=os.getpid() + 1)
        binary = self.maintenance_binary()
        with patch.object(hc_sessions, "start_replacement") as start:
            with self.assertRaisesRegex(ValueError, "status does not match"):
                self.restart_session(old, binary)
        start.assert_not_called()
        self.assertEqual(old.methods, ["hello", "server.status"])

    def test_restart_older_does_not_start_on_rejected_or_lost_acknowledgment(self):
        binary = self.maintenance_binary()
        for ack in (False, None):
            old = self.core(f"ack-{ack}", restart_ack=ack)
            with (
                patch.object(hc_sessions, "managed_process", return_value=True),
                patch.object(hc_sessions, "start_replacement") as start,
            ):
                with self.assertRaises(ValueError):
                    self.restart_session(old, binary)
            start.assert_not_called()
            self.assertEqual(old.methods, ["hello", "server.status", "server.restart"])

    def test_restart_older_does_not_start_if_persistent_identity_changes(self):
        binary = self.maintenance_binary()
        old = self.core(
            "active",
            after_restart=lambda: (old.state / "core.json").write_text('{"id":"changed"}'),
        )
        with (
            patch.object(hc_sessions, "managed_process", return_value=True),
            patch.object(hc_sessions, "start_replacement") as start,
        ):
            with self.assertRaisesRegex(ValueError, "state changed during restart"):
                self.restart_session(old, binary)
        start.assert_not_called()

    def test_restart_older_does_not_start_if_recorded_endpoint_changes(self):
        binary = self.maintenance_binary()
        old = self.core(
            "active",
            after_restart=lambda: (old.state / "core.lock").write_text(
                str(self.home / "other.sock")
            ),
        )
        with (
            patch.object(hc_sessions, "managed_process", return_value=True),
            patch.object(hc_sessions, "start_replacement") as start,
        ):
            with self.assertRaisesRegex(ValueError, "state changed during restart"):
                self.restart_session(old, binary)
        start.assert_not_called()

    def test_restart_older_does_not_start_if_binary_changes(self):
        binary = self.maintenance_binary()
        old = self.core("active", after_restart=lambda: binary.write_text("replaced again"))
        with (
            patch.object(hc_sessions, "managed_process", return_value=True),
            patch.object(hc_sessions, "start_replacement") as start,
        ):
            with self.assertRaisesRegex(ValueError, "installed hc changed during the restart"):
                self.restart_session(old, binary)
        start.assert_not_called()

    def test_restart_older_refuses_unsupported_protocol(self):
        binary = self.maintenance_binary()
        for name, options in (
            ("generation", {"generation": 2}),
            ("method", {"advertised_restart": False}),
        ):
            old = self.core(name, **options)
            with patch.object(hc_sessions, "managed_process", return_value=True):
                with self.assertRaisesRegex(ValueError, "supported restart protocol"):
                    self.restart_session(old, binary)
            self.assertEqual(old.methods, ["hello", "server.status"])

    def test_restart_older_reports_wrong_replacement_without_retry(self):
        binary = self.maintenance_binary()
        old = self.core("active", pid=101)

        def start(path, state, endpoint):
            old.close()
            endpoint.unlink()
            self.core("active", version="0.1.22", pid=102, reopen=True)

        with (
            patch.object(hc_sessions, "peer_pid", side_effect=[101, 102]),
            patch.object(hc_sessions, "managed_process", return_value=True),
            patch.object(hc_sessions, "start_replacement", side_effect=start) as launch,
        ):
            with self.assertRaisesRegex(
                ValueError, "replacement Core identity, version or executable"
            ):
                self.restart_session(old, binary)
        launch.assert_called_once()

    def test_replacement_start_uses_explicit_session_and_sanitizes_inherited_selectors(self):
        binary = self.maintenance_binary()
        old = self.core("active")
        selectors = ("HC_TERMINAL_ID", "HC_TERMINAL_SOCKET", "HC_SCOPE", "TMUX", "HERDR_ENV")
        with (
            patch.dict(os.environ, {key: "irrelevant" for key in selectors}),
            patch.object(
                hc_sessions.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)
            ) as run,
        ):
            hc_sessions.start_replacement(binary, old.state, old.endpoint)
        self.assertEqual(run.call_args.args[0], [binary, "server", "status", "--json"])
        env = run.call_args.kwargs["env"]
        self.assertEqual((env["HC_SESSION"], env["HC_SOCKET"]), ("active", str(old.endpoint)))
        self.assertTrue(all(selector not in env for selector in selectors))

    def native_sleeper(self, binary: Path) -> subprocess.Popen:
        """Use a copied native ELF, including on BusyBox and multicall systems."""
        # `sleep` is not necessarily an ELF executable that works when
        # renamed. Copy the running interpreter itself and give it its usual
        # stdlib location, since the test's copy is outside its prefix.
        shutil.copy2("/proc/self/exe", binary)
        process = subprocess.Popen(
            [binary, "-S", "-c", "import time; print('ready', flush=True); time.sleep(60)"],
            env={**os.environ, "PYTHONHOME": f"{sys.base_prefix}:{sys.base_exec_prefix}"},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
        )
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.wait, timeout=10)
        self.addCleanup(process.terminate)
        ready, _, _ = select.select([process.stdout], [], [], 10)
        self.assertTrue(ready, "copied native executable did not become ready")
        self.assertEqual(process.stdout.readline(), b"ready\n")
        return process

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux executable inode evidence")
    def test_managed_process_accepts_deleted_old_image_but_rejects_it_as_replacement(self):
        binary = self.bin / "managed"
        process = self.native_sleeper(binary)
        self.assertTrue(hc_sessions.managed_process(process.pid, binary, installed=True))
        staged = self.bin / "staged"
        shutil.copy2(binary, staged)
        staged.replace(binary)
        self.assertTrue(hc_sessions.managed_process(process.pid, binary))
        self.assertFalse(hc_sessions.managed_process(process.pid, binary, installed=True))

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux executable inode evidence")
    def test_managed_process_does_not_confuse_literal_deleted_suffix(self):
        binary = self.bin / "managed"
        other = self.bin / "managed (deleted)"
        process = self.native_sleeper(other)
        shutil.copy2(other, binary)
        self.assertFalse(hc_sessions.managed_process(process.pid, binary))

    def test_darwin_deleted_image_uses_kernel_exec_path_for_old_core_only(self):
        binary = self.maintenance_binary()
        with (
            patch.object(hc_sessions.sys, "platform", "darwin"),
            patch.object(hc_sessions.ctypes, "CDLL") as lib,
            patch.object(hc_sessions.ctypes, "get_errno", return_value=errno.ENOENT),
            patch.object(hc_sessions, "darwin_exec_path", return_value=str(binary)) as recorded,
        ):
            lib.return_value.proc_pidpath.return_value = -1
            self.assertTrue(hc_sessions.managed_process(101, binary))
            recorded.assert_called_once_with(101)
            with self.assertRaises(OSError):
                hc_sessions.managed_process(102, binary, installed=True)
            self.assertEqual(recorded.call_count, 1)

    def test_darwin_exec_path_does_not_use_mutable_argv(self):
        record = struct.pack("=i", 1) + b"/other/hc\0\0/managed/hc\0"

        def sysctl(mib, count, buffer, size, *_):
            ctypes.memmove(buffer, record, len(record))
            ctypes.cast(size, ctypes.POINTER(ctypes.c_size_t)).contents.value = len(record)
            return 0

        with (
            patch.object(hc_sessions.ctypes, "CDLL") as lib,
            patch.object(hc_sessions.os, "sysconf", return_value=1024),
        ):
            lib.return_value.sysctl.side_effect = sysctl
            self.assertEqual(hc_sessions.darwin_exec_path(101), "/other/hc")

    def test_remote_ssh_and_et_refuse_old_peers(self):
        (self.home / ".bash_profile").write_text(f'export PATH="{self.bin}:{TOOLS}"\n')
        self.stub("ssh", '#!/bin/sh\nfor arg; do last=$arg; done\nexec sh -c "$last"\n')
        self.stub("et", '#!/bin/sh\necho "$*" >"$HOME/et.log"\n')
        self.stub(
            "ds",
            '#!/bin/sh\n[ "$*" != "--mux hc -h" ] || exit 1\necho "$*" >>"$HOME/peer.log"\n',
        )
        for method in ("ssh", "et"):
            with self.subTest(method=method):
                result = self.ds("--mux", "hc", "peer:alpha", "-c", method)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("does not support --mux hc", result.stderr)
        self.assertFalse((self.home / "peer.log").exists())
        handoff = self.home / ".local/state/ds/attach-next"
        self.assertFalse(handoff.exists())
        self.stub(
            "ds",
            '#!/bin/sh\ncase "$*" in\n'
            '"--mux hc -h") exit 0 ;;\n"@x -h") exit 1 ;;\nesac\n'
            'echo "$*" >>"$HOME/peer.log"\n',
        )
        result = self.ds("--mux", "hc", "peer:alpha", "-c", "ssh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.home / "peer.log").read_text(), "--mux hc :alpha\n")
        result = self.ds("--mux", "hc", "peer:alpha", "-c", "et")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(handoff.read_text(), "--mux\nhc\n:alpha\n")
        self.assertEqual((self.home / "et.log").read_text(), "peer\n")

    def test_native_remote_client(self):
        for args in (
            ("--target", "alpha"),
            ("-L", "1234:4321"),
            ("--mux", "tmux"),
        ):
            result = self.ds("peer", "-c", "hc-remote", *args)
            self.assertNotEqual(result.returncode, 0)
        master, slave = pty.openpty()
        try:
            result = subprocess.run(
                [DS, "peer:alpha", "-c", "hc-remote"],
                env=self.env,
                stdin=slave,
                stdout=slave,
                stderr=slave,
                timeout=5,
            )
        finally:
            os.close(master)
            os.close(slave)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(
            (self.home / "tui.log").read_text().splitlines()[-1],
            "--remote peer --session alpha",
        )

    @unittest.skipUnless(os.environ.get("DS_TEST_HC"), "set DS_TEST_HC to the real hc executable")
    def test_real_core_session_lifecycle(self):
        """Use a private state and runtime directory with an installed Core."""
        hc = Path(os.environ["DS_TEST_HC"]).resolve()
        (self.bin / "hc").unlink()
        (self.bin / "hc").symlink_to(hc)
        runtime = self.home / "r"
        runtime.mkdir(mode=0o700)
        self.env["XDG_RUNTIME_DIR"] = str(runtime)
        self.env["DOTFILES_MUX"] = "hc"
        self.env["USER"] = self.env["LOGNAME"] = os.environ.get("USER", "test")
        self.env["HC_SOCKET"] = "/tmp/irrelevant.sock"
        stale = {
            "TMUX": "/tmp/irrelevant,1,0",
            "TMUX_PANE": "%99",
            "HERDR_ENV": "1",
            "HERDR_PANE_ID": "fake",
            "HERDR_SOCKET_PATH": "/tmp/irrelevant.sock",
        }

        def stop(name: str):
            subprocess.run(
                [hc, "server", "stop"],
                env={
                    **self.env,
                    "HC_SESSION": name,
                    "HC_SOCKET": str(runtime / "herdr-core" / f"{name}.sock"),
                },
                capture_output=True,
                timeout=20,
            )

        for name in ("alpha", "beta"):
            self.addCleanup(stop, name)
            result = self.ds("--mux", "hc", f":{name}", "--no-attach", **stale)
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.ds("-l").stdout, "alpha\nbeta\n")
        script = (
            f'env >"$HOME/core-pane-env"; "{DS}" :alpha; printf "%s" "$?" >"$HOME/core-pane-result"'
        )
        result = subprocess.run(
            [hc, "run", "--json", "--timeout", "10", "bash", "-c", script],
            env={
                **self.env,
                "HC_SESSION": "alpha",
                "HC_SOCKET": str(runtime / "herdr-core/alpha.sock"),
            },
            cwd=self.home,
            capture_output=True,
            text=True,
            timeout=20,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        pane = (self.home / "core-pane-env").read_text()
        self.assertIn("HC_SESSION=alpha\n", pane)
        self.assertIn("TERM_PROGRAM=ghostty\n", pane)
        for variable in stale:
            self.assertNotIn(f"\n{variable}=", f"\n{pane}")
        self.assertEqual((self.home / "core-pane-result").read_text(), "0")
        self.assertEqual(self.ds("-k", ":alpha").returncode, 0)
        self.assertEqual(self.ds("-l").stdout, "beta\n")


if __name__ == "__main__":
    unittest.main()
