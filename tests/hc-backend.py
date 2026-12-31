"""Exercise Core routing against disposable Unix RPC listeners."""

from __future__ import annotations

import json
import os
import pty
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

import clean_env  # noqa: F401

DS = Path(__file__).resolve().parents[1] / "bin/ds"
TOOLS = "/usr/bin:/bin"


class Core:
    """A named core fixture with the same identity and socket files as Core."""

    def __init__(
        self,
        home: Path,
        name: str,
        core_id: str | None = None,
        stall=False,
    ):
        self.state = home / ".local/state/herdr-core" / name
        self.state.mkdir(parents=True)
        self.endpoint = home / f"{name}.sock"
        self.identity = core_id or name
        self.stall = stall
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
        """Answer line RPCs and end the listener on stop."""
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
                                "version": "0.1.22",
                                "generation": 1,
                                "methods": ["server.stop"],
                            }
                        elif method == "terminal.get":
                            data = {
                                "address": request["params"]["terminal"],
                                "pid": os.getpid(),
                                "state": "live",
                            }
                        elif method == "server.stop":
                            data = {"stopped": True}
                        else:
                            raise AssertionError(method)
                        reply = {"jsonrpc": "2.0", "id": request["id"], "result": data}
                        connection.sendall(json.dumps(reply).encode() + b"\n")
                        if method == "server.stop":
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

    def core(self, name: str, core_id: str | None = None, stall=False) -> Core:
        fixture = Core(self.home, name, core_id, stall)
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

    def test_removed_maintenance_flags_do_not_contact_running_core(self):
        core = self.core("active")
        for args in (
            ("--restart-older", str(self.bin / "hc")),
            ("--switch-channel",),
        ):
            with self.subTest(args=args):
                result = self.ds("--mux", "hc", *args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Usage:", result.stderr)
                self.assertNotIn(args[0], result.stderr)
        self.assertEqual(core.methods, [])
        self.assertFalse((self.home / "hc.log").exists())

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
