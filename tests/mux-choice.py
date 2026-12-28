"""Check the one rule for tmux or Herdr over every way in, with real tmux servers.

An explicit --mux wins, then the multiplexer a local command runs in, then
DOTFILES_MUX of the machine that holds the session, then tmux. Two scratch
homes stand for the calling machine and the host. The `ssh` double runs the
command it is given in the host's home, whose login files set the host's own
default, and the Herdr double keeps its running sessions in a file.
"""

from __future__ import annotations

import itertools
import json
import os
import pathlib
import pty
import re
import select
import shlex
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor

import clean_env  # noqa: F401
from fixture_processes import FixtureCase, discard, run, run_tests, stop_tmux

TESTS = pathlib.Path(__file__).resolve().parent
DS = TESTS.parent / "bin" / "ds"
TMUX = shutil.which("tmux")
JQ = shutil.which("jq")
BASH = shutil.which("bash")
ZSH = shutil.which("zsh")

HERDR = """#!/bin/sh
printf '%s\\n' "$*" >>"$HOME/herdr.log"
case "$*" in
  'session list --json') [ -z "${HERDR_HANGS:-}" ] || exec sleep 60; cat "$HOME/herdr.json" ;;
esac
"""

# What /etc/profile and the scratch login files may leave in PATH: nothing else
# that is installed here takes part.
TOOLS = "/usr/bin:/bin"

SSH = """#!/bin/sh
# ssh [-t|-T|-L x|-R x] [--] HOST COMMAND: run COMMAND as HOST's login would.
while :; do
  case "$1" in
    -L | -R) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
shift
exec env -i HOME="$PEER_HOME" PATH="$PEER_HOME/bin:$TOOLS" TERM=xterm LANG=en_US.UTF-8 \\
  TMUX_TMPDIR="$PEER_HOME/t" TMPDIR="$PEER_HOME/t" TOOLS="$TOOLS" SHELL="$SHELL" \\
  DS_AGENT_LINK=off sh -c "$*"
"""

# The exact command that callers sent before hosts chose for themselves. A
# running autossh repeats this text at each reconnect, for as long as it lives,
# so it must reach the same tmux session whatever the host prefers by then.
FROZEN = (
    'remote_ds=$(command -v ds 2>/dev/null) && [ -x "$remote_ds" ] || '
    '{ printf "%s\\n" "ds: not found on remote PATH" >&2; exit 127; }; '
    "export DOTFILES_MUX=tmux; "
    'if ds_usage=$("$remote_ds" @x -h </dev/null 2>/dev/null) && case $ds_usage in '
    '*"ds [session] [@host]"*) true ;; *) false ;; esac; then exec "$remote_ds" ds ; fi; '
    'exec "$remote_ds" :ds '
)


class Machine:
    """A scratch home with its own tmux server, Herdr double and default."""

    def __init__(self, root: pathlib.Path, name: str) -> None:
        self.home = root / name
        for folder in ("bin", "t", ".config/ds"):
            (self.home / folder).mkdir(parents=True)
        (self.home / "t").chmod(0o700)
        for tool, source in (("tmux", TMUX), ("ds", DS), ("jq", JQ), ("bash", BASH)):
            (self.home / "bin" / tool).symlink_to(source)
        self.stub("herdr", HERDR)
        self.stub("ssh", SSH)
        # `et` and `autossh` get the command another way; see test_transports.
        self.stub("autossh", '#!/bin/sh\nshift\nhost=$1\nshift 2\nexec ssh -t "$host" "$@"\n')
        self.stub("et", "#!/bin/sh\nexit 0\n")
        self.stub("termnav", '#!/bin/sh\n[ "$1" = ssh ] || exit 1\nexec "$@"\n')
        self.herdr_sessions()
        self.default("")
        self.socket = self.home / "t" / f"tmux-{os.getuid()}" / "default"
        self.env = {
            "HOME": str(self.home),
            "PATH": f"{self.home / 'bin'}:{TOOLS}",
            "TOOLS": TOOLS,
            "TERM": "xterm",
            "LANG": "en_US.UTF-8",
            "TMUX_TMPDIR": str(self.home / "t"),
            # ds keeps its start lock here; it must not be the user's own.
            "TMPDIR": str(self.home / "t"),
            "SHELL": BASH,
            "DS_SHELL_NAME": "bash",
            "DS_AGENT_LINK": "off",
        }

    def stub(self, name: str, text: str) -> None:
        path = self.home / "bin" / name
        path.unlink(missing_ok=True)
        path.write_text(text)
        path.chmod(0o755)

    def default(self, mux: str) -> None:
        """Set DOTFILES_MUX in the login files, as this machine's own default."""
        line = f"export DOTFILES_MUX={mux}\n" if mux else ""
        path = 'export PATH="$HOME/bin:$TOOLS"\n'
        (self.home / ".bash_profile").write_text(path + line)

    def herdr_sessions(self, *names: str) -> None:
        rows = [{"name": n, "running": True, "socket_path": f"/tmp/x-{n}.sock"} for n in names]
        (self.home / "herdr.json").write_text(json.dumps({"sessions": rows}))

    def tmux(self, *args: str) -> str:
        argv = [TMUX, "-S", self.socket, "-f", "/dev/null", *args]
        result = run(argv, env=self.env, text=True, timeout=15)
        return result.stdout.strip()

    def ensure_server(self) -> None:
        self.socket.parent.mkdir(mode=0o700, exist_ok=True)
        self.tmux("new-session", "-d", "-s", "keep", "exec cat")

    def opened(self, name: str) -> list[str]:
        """Name the multiplexers in which session `name` was opened."""
        found = []
        if name in self.tmux("list-sessions", "-F", "#{session_name}").splitlines():
            found.append("tmux")
        log = self.home / "herdr.log"
        if log.exists() and f"session attach {name}" in log.read_text().splitlines():
            found.append("herdr")
        return found


@unittest.skipUnless(TMUX and JQ, "tmux or jq is unavailable")
class MuxChoice(FixtureCase):
    def setUp(self) -> None:
        root = pathlib.Path(tempfile.mkdtemp(prefix="ds-mux-", dir="/tmp"))
        self.addCleanup(discard, root)
        self.caller = Machine(root, "caller")
        self.host = Machine(root, "host")
        for machine in (self.caller, self.host):
            self.addCleanup(stop_tmux, TMUX, machine.socket)
            machine.ensure_server()
        self.caller.env["PEER_HOME"] = str(self.host.home)
        self.count = 0

    def ds(
        self, *args: str, machine: Machine | None = None, **env: str
    ) -> subprocess.CompletedProcess:
        machine = machine or self.caller
        return run([BASH, DS, *args], env={**machine.env, **env}, text=True, timeout=30)

    def name(self) -> str:
        self.count += 1
        return f"case-{self.count}"

    def inside(self, mux: str) -> dict[str, str]:
        """The variables of a pane of the caller's own `mux`."""
        if mux == "tmux":
            ident = self.caller.tmux("display-message", "-p", "-t", "keep", "#{pid},#{session_id}")
            return {
                "TMUX": f"{self.caller.socket},{ident.replace('$', '')}",
                "TERM_PROGRAM": "tmux",
            }
        if mux == "herdr":
            return {"HERDR_ENV": "1", "HERDR_PANE_ID": "w:p", "TERM_PROGRAM": "herdr"}
        return {}

    def check_all(self, check, cases) -> None:
        """Run independent cases a few at a time; each opens its own session."""
        cases = [(self.name(), *case) for case in cases]
        with ThreadPoolExecutor(4) as pool:
            results = [(case, pool.submit(check, *case)) for case in cases]
        for case, result in results:
            with self.subTest(case=case):
                seen, expected, note = result.result()
                self.assertEqual(seen, expected, note)

    def test_local_commands(self) -> None:
        panes = {mux: self.inside(mux) for mux in ("", "tmux", "herdr")}

        def check(name: str, explicit: str, inside: str, default: str):
            chosen = explicit or inside or default or "tmux"
            choice = ["--mux", explicit] if explicit else []
            result = self.ds(*choice, f":{name}", **panes[inside], DOTFILES_MUX=default)
            seen = (self.caller.opened(name), self.host.opened(name))
            if chosen == "herdr" and inside == "herdr":
                # Herdr cannot nest or switch a client: a refusal, not tmux.
                self.assertIn("Herdr pane", result.stderr)
                return seen, ([], []), result.stderr
            return seen, ([chosen], []), result.stderr

        muxes = ("", "tmux", "herdr")
        self.check_all(check, itertools.product(muxes, muxes, muxes))

    def test_remote_commands_follow_the_host(self) -> None:
        panes = {mux: self.inside(mux) for mux in ("", "tmux", "herdr")}
        for default in ("", "tmux", "herdr"):
            self.host.default(default)

            def check(name: str, explicit: str, inside: str, preference: str, default=default):
                choice = ["--mux", explicit] if explicit else []
                env = {**panes[inside], "DOTFILES_MUX": preference}
                result = self.ds(*choice, f"host:{name}", **env)
                seen = (self.host.opened(name), self.caller.opened(name))
                return (
                    seen,
                    ([explicit or default or "tmux"], []),
                    (default, result.stderr),
                )

            self.check_all(
                check,
                itertools.product(("", "tmux", "herdr"), ("", "tmux", "herdr"), ("", "herdr")),
            )

    def test_transports(self) -> None:
        """autossh carries the same command; ET leaves its arguments for the login."""
        for method, default in itertools.product(("autossh", "et"), ("tmux", "herdr")):
            with self.subTest(method=method, default=default):
                self.host.default(default)
                name = self.name()
                self.ds(f"host:{name}", "-c", method, DOTFILES_MUX="herdr")
                if method == "et":
                    handoff = self.host.home / ".local/state/ds/attach-next"
                    self.ds(
                        *handoff.read_text().splitlines(),
                        machine=self.host,
                        DOTFILES_MUX=default,
                    )
                    handoff.unlink()
                self.assertEqual(self.host.opened(name), [default])

    def test_remote_management_follows_the_host(self) -> None:
        self.host.tmux("new-session", "-d", "-s", "work", "exec cat")
        self.host.herdr_sessions("work")
        self.host.default("herdr")
        listed = self.ds("-l", "host")
        self.assertEqual(listed.stdout, "work\n")
        self.assertIn("also running: 2 tmux sessions", listed.stderr)
        stopped = self.ds("-k", "host:work")
        self.assertIn("stopped Herdr session work", stopped.stdout)
        self.assertIn("work", self.host.tmux("list-sessions"))
        listed = self.ds("--mux", "tmux", "-l", "host")
        self.assertIn("work: 1 windows", listed.stdout)
        self.assertNotIn("also running", listed.stderr)
        self.host.default("tmux")
        self.assertIn("killed work", self.ds("-k", "host:work").stdout)

    def test_herdr_host_refuses_what_only_tmux_can(self) -> None:
        self.host.default("herdr")
        for args in (
            ("--killall", "host"),
            ("host:work", "--no-attach"),
            ("host:work", "--share-via", "upterm"),
        ):
            with self.subTest(args=args):
                result = self.ds(*args)
                self.assertEqual(result.returncode, 1)
                self.assertIn("--mux tmux", result.stdout + result.stderr)
                self.assertEqual(self.host.opened("work"), [])
                self.assertIn("keep", self.host.tmux("list-sessions"))

    def test_no_empty_twin(self) -> None:
        self.caller.tmux("new-session", "-d", "-s", "work", "exec cat")
        self.caller.tmux("new-session", "-d", "-s", "ds", "exec cat")
        self.caller.herdr_sessions("other", "both")
        self.caller.tmux("new-session", "-d", "-s", "both", "exec cat")
        cases = (
            # name, default, opened instead of refused
            ("work", "herdr", False),
            ("other", "tmux", False),
            ("both", "herdr", True),
            ("ds", "herdr", True),
        )
        for name, default, opens in cases:
            with self.subTest(name=name, default=default):
                before = self.caller.opened(name)
                result = self.ds(f":{name}", DOTFILES_MUX=default)
                if opens:
                    self.assertIn("herdr", self.caller.opened(name))
                    continue
                other = "tmux" if default == "herdr" else "herdr"
                self.assertEqual(result.returncode, 1)
                self.assertIn(f"repeat the command with --mux {other}", result.stderr)
                self.assertIn(f"or with --mux {default} for a new one", result.stderr)
                self.assertEqual(self.caller.opened(name), before)
                # An explicit choice may create the twin.
                self.ds("--mux", default, f":{name}")
                self.assertIn(default, self.caller.opened(name))

    def test_twin_advice_names_only_what_can_work(self) -> None:
        self.caller.herdr_sessions("other")
        result = self.ds(":other", "--no-attach")
        self.assertIn("repeat the command with --mux tmux for a new tmux session", result.stderr)
        self.assertNotIn("--mux herdr", result.stderr)
        self.caller.tmux("new-session", "-d", "-s", "work", "exec cat")
        result = self.ds(":work", **self.inside("herdr"))
        self.assertIn("repeat the command with --mux tmux\n", result.stderr)

    def test_no_empty_twin_on_a_host(self) -> None:
        self.host.tmux("new-session", "-d", "-s", "work", "exec cat")
        self.host.default("herdr")
        result = self.ds("host:work")
        self.assertIn("a tmux session named work is running", result.stderr)
        self.assertEqual(self.host.opened("work"), ["tmux"])

    def test_remote_target_follows_the_host(self) -> None:
        self.host.herdr_sessions("there")
        self.host.default("herdr")
        self.ds("host", "--target", "there")
        self.assertIn("--session there client", (self.host.home / "herdr.log").read_text())

    def test_a_herdr_pane_looks_at_the_default_tmux_server(self) -> None:
        """A pane can carry the TMUX of the terminal that Herdr was started in."""
        self.caller.tmux("new-session", "-d", "-s", "work", "exec cat")
        env = {**self.inside("herdr"), "TMUX": f"{self.caller.home}/gone,1,0"}
        self.assertIn("a tmux session named work is running", self.ds(":work", **env).stderr)

    def test_a_multiplexer_that_hangs_costs_seconds_not_the_command(self) -> None:
        name = self.name()
        start = time.monotonic()
        result = self.ds(f":{name}", HERDR_HANGS="1")
        self.assertLess(time.monotonic() - start, 10)
        self.assertEqual(self.caller.opened(name), ["tmux"])
        self.assertIn(f"could not ask Herdr for a session named {name}", result.stderr)
        listed = self.ds("-l", HERDR_HANGS="1")
        self.assertIn("could not ask Herdr for its sessions", listed.stderr)

    def test_a_frozen_tmux_server_does_not_hold_a_herdr_command(self) -> None:
        """A tmux client leaves its stdout with the server, which never closes it."""
        self.caller.herdr_sessions("ds")
        server = int(self.caller.tmux("display-message", "-p", "#{pid}"))
        self.addCleanup(os.kill, server, signal.SIGCONT)
        os.kill(server, signal.SIGSTOP)
        for args in ((":new",), ("-l",), ("--target", "nope"), ("-k", ":nope")):
            with self.subTest(args=args):
                start = time.monotonic()
                result = self.ds(*args, DOTFILES_MUX="herdr")
                self.assertLess(time.monotonic() - start, 10)
                self.assertIn("could not ask tmux for", result.stderr)
        log = (self.caller.home / "herdr.log").read_text()
        self.assertIn("session attach new", log)

    def test_empty_target_gets_no_hint(self) -> None:
        result = self.ds("--target", "")
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("Herdr", result.stderr)

    def test_stop_key_gives_the_terminal_back(self) -> None:
        """`C-b C-z` stops the tmux client only; no ds may wait behind it."""
        for name, exists in (("stop-old", True), ("stop-new", False)):
            with self.subTest(exists=exists):
                if exists:
                    self.caller.tmux("new-session", "-d", "-s", name)
                pid, terminal = pty.fork()
                if pid == 0:
                    os.execve(BASH, ["bash", "--norc", "--noprofile", "-i"], self.caller.env)
                self.addCleanup(os.close, terminal)
                os.write(terminal, f"ds :{name}\n".encode())
                self.wait_attached(terminal, name)
                os.write(terminal, b"\x02\x1a")
                self.read_until(terminal, b"Stopped")
                # The shell expands this, so its echo does not count.
                os.write(terminal, b"echo back-$((40 + 2))\n")
                self.read_until(terminal, b"back-42")
                os.write(terminal, b"fg\n")
                self.wait_attached(terminal, name)
                os.write(terminal, b"\x02d")
                self.read_until(terminal, b"detached")
                os.write(terminal, b"echo status-$?; exit\n")
                self.read_until(terminal, b"status-0")

    @unittest.skipUnless(ZSH, "zsh is unavailable")
    def test_stop_key_in_a_zsh_login(self) -> None:
        """zsh takes over while it still starts, and says what happened."""
        home = self.caller.home
        (home / ".zshrc").write_text('PATH="$HOME/bin:$TOOLS"\neval "$(ds init zsh)"\n')
        login = {"SSH_CONNECTION": "192.0.2.1 1 192.0.2.2 22", "SSH_TTY": "/dev/tty"}
        env = {**self.caller.env, **login, "DS_SSH_AUTO_ATTACH": "login"}
        pid, terminal = pty.fork()
        if pid == 0:
            os.execve(ZSH, ["zsh", "-o", "no_global_rcs", "-l"], env)
        self.addCleanup(os.close, terminal)
        self.wait_attached(terminal, "login")
        os.write(terminal, b"\x02\x1a")
        self.read_until(terminal, b"the session is stopped; fg returns to it")
        os.write(terminal, b"echo back-$((40 + 2))\n")
        self.read_until(terminal, b"back-42")
        os.write(terminal, b"fg\n")
        self.wait_attached(terminal, "login")

    def test_renamed_new_session_is_attached(self) -> None:
        """A tmux hook may rename a session as soon as ds has made it."""
        self.caller.tmux("set-hook", "-g", "session-created", 'rename-session "#{session_name}-x"')
        pid, terminal = pty.fork()
        if pid == 0:
            os.execve(BASH, ["bash", str(DS), ":renamed"], self.caller.env)
        self.addCleanup(os.close, terminal)
        self.wait_attached(terminal, "renamed-x")
        self.assertEqual(self.caller.opened("renamed"), [])
        self.assertEqual(list((self.caller.home / "t").glob("ds-*/created.*")), [])

    def read_until(self, terminal: int, text: bytes, seconds: float = 15) -> None:
        """Read a terminal until `text` appears; without a reader its program blocks."""
        seen, end = b"", time.monotonic() + seconds
        while text not in seen:
            if time.monotonic() > end:
                self.fail(f"no {text!r} in the terminal: {seen[-400:]!r}")
            if select.select([terminal], [], [], 0.1)[0]:
                seen += os.read(terminal, 65536)

    def wait_attached(self, terminal: int, name: str) -> None:
        end = time.monotonic() + 15
        # A stopped client stays in the list, with a flag.
        look = (
            "list-clients",
            "-F",
            "#{client_session} #{?#{m:*suspended*,#{client_flags}},stopped,}",
        )
        while self.caller.tmux(*look) != name:
            self.assertLess(time.monotonic(), end, f"{name} has no client")
            while select.select([terminal], [], [], 0.05)[0]:
                os.read(terminal, 65536)

    def test_wrong_default_is_an_error(self) -> None:
        result = self.ds(":work", DOTFILES_MUX="screen")
        self.assertEqual(result.returncode, 1)
        self.assertIn("must be tmux, herdr or hc, not screen; --mux works", result.stderr)
        self.assertEqual(self.caller.opened("work"), [])
        self.host.default("screen")
        self.assertIn("must be tmux, herdr or hc, not screen", self.ds("host:work").stderr)
        self.assertEqual(self.host.opened("work"), [])
        # Shell startup must survive it, and an explicit choice needs no default.
        self.assertEqual(self.ds("init", "bash", DOTFILES_MUX="screen").returncode, 0)
        self.ds("--mux", "tmux", ":work", DOTFILES_MUX="screen")
        self.assertEqual(self.caller.opened("work"), ["tmux"])

    def test_missing_multiplexer_names_the_other(self) -> None:
        # A PATH without the system's own tmux.
        tools = self.caller.home / "tools"
        tools.mkdir()
        for tool in ("env", "cat", "sed", "id", "ps", "date", "mkdir", "rm", "uname"):
            source = shutil.which(tool)
            if source:
                (tools / tool).symlink_to(source)
        for missing, other in (("herdr", "tmux"), ("tmux", "herdr")):
            with self.subTest(missing=missing):
                program = self.caller.home / "bin" / missing
                program.rename(self.caller.home / missing)
                path = f"{self.caller.home / 'bin'}:{tools}"
                result = self.ds(":work", DOTFILES_MUX=missing, PATH=path)
                (self.caller.home / missing).rename(program)
                self.assertEqual(result.returncode, 127)
                self.assertIn(
                    f"{missing} is not on PATH on this host; repeat the command with --mux {other}",
                    result.stderr,
                )

    def test_frozen_links_stay_in_their_tmux_session(self) -> None:
        self.ds(":ds", "--no-attach", machine=self.host)
        self.host.tmux("split-window", "-t", "=ds:", "exec cat")
        # A pty would resize the window; a client without one attaches as far
        # as the terminal check, after every choice was made.
        fields = [
            "pid",
            "session_id",
            "session_created",
            "session_name",
            "pane_id",
            "pane_pid",
        ]
        look = ("list-panes", "-a", "-F", " ".join(f"#{{{field}}}" for field in fields))
        before = (self.host.tmux(*look), self.host.tmux("show-options", "-t", "=ds:"))
        for default, running in itertools.product(("", "tmux", "herdr"), ((), ("ds",))):
            with self.subTest(default=default, herdr=running):
                self.host.default(default)
                self.host.herdr_sessions(*running)
                line = f"NO_MUX=1 NO_TMUX=1 DS_SHELL_NAME=bash bash -lc {shlex.quote(FROZEN)}"
                result = run(
                    ["ssh", "-t", "host", line],
                    env=self.caller.env,
                    executable=str(self.caller.home / "bin" / "ssh"),
                    text=True,
                    timeout=30,
                )
                self.assertRegex(
                    result.stdout + result.stderr, re.compile("terminal", re.IGNORECASE)
                )
                after = (
                    self.host.tmux(*look),
                    self.host.tmux("show-options", "-t", "=ds:"),
                )
                self.assertEqual(after, before)
                self.assertFalse((self.host.home / "herdr.log").exists())


if __name__ == "__main__":
    run_tests()
