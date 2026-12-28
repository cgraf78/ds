"""End-to-end `ds agent-link` over real OpenSSH (and ET when installed).

A private sshd on loopback forwards real ssh-agent sockets into logins whose
shell runs `ds init` with auto-attach, on a private tmux server whose config
installs the ds hooks. Everything lives in a temporary HOME; the caller's
agents, agent link, and tmux server are never used. Skips when sshd, ssh,
ssh-agent, or tmux is missing.
"""

from __future__ import annotations

import ctypes
import fcntl
import os
import pty
import pwd
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
from collections.abc import Callable
from contextlib import ExitStack
from pathlib import Path

import clean_env  # noqa: F401
from fixture_processes import descendants, protected, reap, stop, stop_tmux, supervise, wait_closed
from fixture_tools import tool_path

LOOPBACK = "127.0.0.1"
DS = Path(__file__).resolve().parents[1] / "bin/ds"
FAILURES: list[str] = []


def check(label, ok, detail=""):
    print(f"  {'PASS' if ok else 'FAIL'}: {label}" + (f" ({detail})" if detail and not ok else ""))
    if not ok:
        FAILURES.append(label)


def wait_for(predicate, seconds=15.0):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.1)
    return predicate()


def free_port():
    with socket.socket() as s:
        s.bind((LOOPBACK, 0))
        return s.getsockname()[1]


def listening(port):
    with socket.socket() as s:
        s.settimeout(0.2)
        return s.connect_ex((LOOPBACK, port)) == 0


def find_sshd():
    for candidate in (shutil.which("sshd"), "/usr/sbin/sshd", "/usr/bin/sshd"):
        if candidate and os.access(candidate, os.X_OK):
            return candidate
    return None


class Fixture:
    def __init__(self, stack: ExitStack, root: Path):
        self.stack = stack
        self.root = root
        self.home = root / "home"
        self.bin = root / "bin"
        self.link = self.home / ".ssh/auth_sock"
        self.socket = root / "tmux.sock"
        self.real_tmux = shutil.which("tmux")
        self.user = pwd.getpwuid(os.getuid()).pw_name
        self.children: list[subprocess.Popen] = []
        self.clients: dict[int, int] = {}
        self.server = None
        self.herdr = None
        self.stack.callback(self.cleanup)

    def cleanup(self) -> None:
        """Stop the producers first. Keep the private socket reachable until the end."""
        server_pid = self.server.pid if self.server else None
        # ExitStack still runs later stages after an individual stop fails.
        with ExitStack() as cleanup:
            cleanup.callback(reap)
            if self.server:
                cleanup.callback(stop, self.server)
            cleanup.callback(stop_tmux, self.real_tmux, self.socket)
            owned = {}
            if self.herdr:
                path = self.home / ".config/herdr/sessions" / self.herdr / "herdr.sock"
                cleanup.callback(wait_closed, path)
            cleanup.callback(reap, owned, exclude=server_pid)
            if self.herdr:
                cleanup.callback(
                    subprocess.run,
                    ["herdr", "--session", self.herdr, "server", "stop"],
                    env=self.base_env(),
                    capture_output=True,
                    timeout=5,
                    check=False,
                )
            for child in self.children:
                cleanup.callback(stop, child)
            for pid, fd in self.clients.items():
                cleanup.callback(os.close, fd)
                cleanup.callback(_kill, pid)
            owned.update(descendants(server_pid))

    @protected()
    def spawn(self, cmd, env=None, **kw):
        child = subprocess.Popen(
            cmd,
            env=env or self.base_env(),
            start_new_session=True,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=kw.pop("stderr", subprocess.DEVNULL),
            **kw,
        )
        self.children.append(child)
        return child

    def base_env(self):
        return {
            "HOME": str(self.home),
            "PATH": self.path,
            "USER": self.user,
            "LOGNAME": self.user,
            "LANG": "C.UTF-8",
            "TERM": "xterm-256color",
            "TMPDIR": str(self.root / "tmp"),
            "TMUX_TMPDIR": "/dev/null",
        }

    def setup(self):
        for d in (self.home / ".ssh", self.bin, self.root / "tmp", self.root / "s"):
            d.mkdir(parents=True, exist_ok=True)
        os.chmod(self.home / ".ssh", 0o700)
        (self.bin / "ds").symlink_to(DS)
        self.tools = {
            name: Path(found)
            for name in ("bash", "herdr", "et", "etterminal", "etserver", "zsh")
            if (found := shutil.which(name))
        }
        self.path = tool_path(self.bin, self.tools, "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        # ET launches ssh itself. HOME alone doesn't isolate OpenSSH, which
        # also uses the account database to find config and identity files.
        ssh = self.bin / "ssh"
        ssh.write_text('#!/bin/sh\nexec /usr/bin/ssh -F /dev/null -o IdentityFile=none "$@"\n')
        ssh.chmod(0o700)
        conf = self.root / "tmux.conf"
        conf.write_text(
            'set -g update-environment "SSH_AUTH_SOCK"\n'
            "run-shell 'if command -v ds >/dev/null 2>&1; then "
            "ds agent-link tmux-hooks --apply >/dev/null 2>&1; fi'\n"
        )
        shim = self.bin / "tmux"
        # -D keeps the server waitable and -N forbids a racing login from
        # starting a replacement once teardown begins.
        cmd = [self.real_tmux, "-S", str(self.socket), "-f", str(conf)]
        self.broken = self.root / "tmux-broken"
        shim.write_text(
            f"#!/bin/sh\n[ ! -e {self.broken} ] || {{ echo 'tmux: broken' >&2; exit 1; }}\n"
            f'exec {shlex.join(cmd)} -N "$@"\n'
        )
        shim.chmod(0o755)
        parent = os.getpid()

        def follow_parent() -> None:
            # Before any drain threads exist, request TERM even on parent SIGKILL.
            if ctypes.CDLL(None).prctl(1, signal.SIGTERM, 0, 0, 0) or os.getppid() != parent:
                os._exit(1)

        with protected():
            self.server = subprocess.Popen(
                [*cmd, "-D"],
                env=self.base_env(),
                start_new_session=True,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                preexec_fn=follow_parent if sys.platform.startswith("linux") else None,
            )
        if not wait_for(
            lambda: self.tmux("display-message", "-p", "#{pid}") == str(self.server.pid), 5
        ):
            raise AssertionError(f"tmux did not start on {self.socket}")
        rc = 'export HISTFILE=/dev/null\nDS_SSH_AUTO_ATTACH=ds\neval "$(ds init {shell})"\n'
        (self.home / ".zshrc").write_text(rc.format(shell="zsh"))
        (self.home / ".bashrc").write_text(rc.format(shell="bash"))
        (self.home / ".bash_profile").write_text(". ~/.bashrc\n")
        key = self.root / "key"
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key)], check=True)
        subprocess.run(
            ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(self.root / "host")],
            check=True,
        )
        self.key = key
        (self.root / "known_hosts").write_text(f"fixture {(self.root / 'host.pub').read_text()}")

    def agent(self, name):
        sock = self.root / "s" / name
        agent = self.spawn(["ssh-agent", "-D", "-a", str(sock)])
        if (
            not wait_for(lambda: sock.is_socket() or agent.poll() is not None, 5)
            or agent.poll() is not None
        ):
            raise AssertionError(f"ssh-agent did not start on {sock}")
        subprocess.run(
            ["ssh-add", "-q", str(self.key)],
            env={**self.base_env(), "SSH_AUTH_SOCK": str(sock)},
            check=True,
            stderr=subprocess.DEVNULL,
        )
        return sock, agent

    def start_sshd(self, sshd):
        port = free_port()
        login = self.root / "login"
        shell = os.environ.get("AGENT_LINK_E2E_SHELL", "zsh" if shutil.which("zsh") else "bash")
        shell_path = shlex.quote(shutil.which(shell, path=self.path))
        # Run the login shell with the fixture HOME and PATH; sshd keeps the
        # forwarded agent and connection variables it set.
        login.write_text(
            "#!/bin/sh\n"
            f"export HOME={self.home} TMPDIR={self.root / 'tmp'}\n"
            # sshd passes nothing on. The files of a login shell can put another
            # tmux before the stand-in, and it must not find a live server.
            "export TMUX_TMPDIR=/dev/null\n"
            f"export PATH={shlex.quote(self.path)}\n"
            # sshd starts this with the account's own shell, whose login files may
            # choose Herdr as this machine's default.
            "unset TMUX TMUX_PANE BASH_ENV ENV ZDOTDIR DOTFILES_MUX\n"
            'cd "$HOME" || exit 1\n'
            'if [ -n "$SSH_ORIGINAL_COMMAND" ]; then exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"; fi\n'
            # System-wide zsh rc files differ by distribution (and some run an
            # interactive compinit audit), so the login reads only the fixture's.
            + (
                f"exec {shell_path} -o no_global_rcs -l\n"
                if shell == "zsh"
                else f"exec {shell_path} -l\n"
            )
        )
        login.chmod(0o755)
        config = self.root / "sshd_config"
        config.write_text(
            f"ListenAddress {LOOPBACK}\nPort {port}\nPidFile {self.root / 'sshd.pid'}\n"
            f"HostKey {self.root / 'host'}\nAuthorizedKeysFile {self.key}.pub\n"
            f"AllowUsers {self.user}\n"
            "UsePAM no\nStrictModes no\nAuthenticationMethods publickey\nPermitUserRC no\n"
            "AllowAgentForwarding yes\nAllowTcpForwarding no\nX11Forwarding no\n"
            f"ForceCommand {login}\n"
        )
        log = self.stack.enter_context((self.root / "sshd.log").open("ab"))
        self.spawn([sshd, "-D", "-e", "-f", str(config)], stderr=log)
        if not wait_for(lambda: listening(port), 10):
            raise SystemExit(f"sshd did not start: {(self.root / 'sshd.log').read_text()[-2000:]}")
        self.port = port

    def ssh_argv(self, agent, *extra):
        return [
            "ssh",
            "-p",
            str(self.port),
            "-o",
            "HostKeyAlias=fixture",
            "-o",
            f"UserKnownHostsFile={self.root / 'known_hosts'}",
            "-o",
            "GlobalKnownHostsFile=/dev/null",
            "-o",
            "StrictHostKeyChecking=yes",
            "-o",
            "BatchMode=yes",
            "-o",
            f"IdentityAgent={agent}",
            "-o",
            "IdentitiesOnly=no",
            "-o",
            "ForwardAgent=yes",
            "-o",
            "ControlMaster=no",
            "-o",
            "ControlPath=none",
            *extra,
            f"{self.user}@{LOOPBACK}",
        ]

    def interactive(self, agent, *extra, command=None):
        """Start an ssh client on a pseudo-terminal; return its PID."""
        argv = self.ssh_argv(agent, "-tt", *extra)
        if command:
            argv.append(command)
        return self.pty_spawn(argv)

    @protected()
    def pty_spawn(self, argv):
        pid, fd = pty.fork()
        if pid == 0:
            try:
                os.execvpe(argv[0], argv, self.base_env())
            finally:
                os._exit(127)
        self.clients[pid] = fd
        _winsize(fd)
        _drain_forever(fd, pid)
        return pid

    def target(self):
        try:
            return os.readlink(self.link)
        except OSError:
            return ""

    def tmux(self, *args):
        return subprocess.run(
            [self.real_tmux, "-S", self.socket, *args],
            timeout=3,
            capture_output=True,
            text=True,
            check=False,
        ).stdout.strip()


TRANSCRIPTS: dict[int, tuple[bytearray, threading.Thread]] = {}


def _drain_forever(fd, pid):
    """Keep reading a client's terminal so it never blocks on a full pty
    buffer (a blocked ssh client stops relaying its forwarded agent). The
    tail is kept for failure reports."""
    buffer = bytearray()

    def loop():
        try:
            while chunk := os.read(fd, 65536):
                buffer.extend(chunk)
                del buffer[:-8192]
        except OSError:
            pass

    reader = threading.Thread(target=loop, daemon=True)
    TRANSCRIPTS[pid] = buffer, reader
    reader.start()


def report_failure(fixture, pid):
    """Print what a failing login saw, and sshd's log."""
    text = bytes(TRANSCRIPTS[pid][0]).decode(errors="replace")
    print("    client terminal tail:", text[-1500:].replace("\x1b", "^["))
    log = fixture.root / "sshd.log"
    if log.exists():
        print("    sshd log tail:", log.read_text(errors="replace")[-1500:])


def _winsize(fd):
    # Herdr refuses a terminal that reports a zero-sized grid.
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))


def _kill(pid):
    """Stop a direct child: TERM, then KILL after a grace period, and reap it."""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            if os.waitpid(pid, os.WNOHANG)[0]:
                return
            os.kill(pid, sig)
            if wait_for(lambda: os.waitpid(pid, os.WNOHANG)[0], 3):
                return
        except (ProcessLookupError, ChildProcessError):
            return
    raise AssertionError(f"PTY child {pid} survived SIGKILL")


def forwarded(target):
    """A socket sshd created for a forwarded agent (path layout varies by version)."""
    name = os.path.basename(target or "")
    return bool(target) and (
        ("/ssh-" in target and name.startswith("agent."))
        or ("/.ssh/agent/" in target and ".sshd." in name)
    )


def run(fixture: Fixture, sshd):
    fixture.setup()
    a1, _ = fixture.agent("a1")
    a2, second_agent = fixture.agent("a2")
    fixture.start_sshd(sshd)

    print("=== ssh login with ds auto-attach ===")
    c1 = fixture.interactive(a1)
    first = wait_for(lambda: forwarded(fixture.target()) and fixture.target())
    check(
        "an ssh -A login that auto-attaches moves the link to its forwarded agent",
        bool(first),
        fixture.target(),
    )
    if not first:
        report_failure(fixture, c1)
    wait_for(
        lambda: fixture.tmux("has-session", "-t", "=ds") == "" and fixture.tmux("list-clients")
    )
    env = fixture.tmux("show-environment", "-t", "=ds", "SSH_AUTH_SOCK")
    check("the tmux session carries the link", env == f"SSH_AUTH_SOCK={fixture.link}", env)
    probe = subprocess.run(
        ["ssh-add", "-l"],
        env={**fixture.base_env(), "SSH_AUTH_SOCK": str(fixture.link)},
        capture_output=True,
        check=False,
    )
    check(
        "the link reaches the client's agent", probe.returncode == 0, probe.stderr.decode()[-200:]
    )

    print("=== ssh host cmd ===")
    before = fixture.target()
    subprocess.run(fixture.ssh_argv(a2) + ["true"], env=fixture.base_env(), check=False, timeout=30)
    check("a command session never moves the link", fixture.target() == before, fixture.target())

    print("=== second client, plain tmux attach ===")
    time.sleep(1.2)  # tmux client creation times have one-second resolution
    c2 = fixture.interactive(a2, command="NO_MUX=1 exec tmux attach -t ds")
    second = wait_for(
        lambda: forwarded(fixture.target()) and fixture.target() != first and fixture.target()
    )
    check("a newer plain tmux attach (no ds) moves the link", bool(second), fixture.target())

    print("=== newest client goes away ===")
    _kill(c2)
    back = wait_for(lambda: fixture.target() == first)
    check("the link falls back to the remaining client's agent", bool(back), fixture.target())
    if not back or os.environ.get("AGENT_LINK_E2E_DEBUG"):
        state = fixture.home / ".local/state/ds"
        for f in sorted(state.glob("agent-link.*")):
            if f.is_file():
                print(f"    {f.name}: {f.read_text()!r}")
        print(f"    first={first} second={second}")
        print(
            f"    clients: {fixture.tmux('list-clients', '-F', '#{client_name} #{client_pid}')!r}"
        )
    probe = subprocess.run(
        ["ssh-add", "-l"],
        env={**fixture.base_env(), "SSH_AUTH_SOCK": str(fixture.link)},
        capture_output=True,
        check=False,
    )
    check("panes keep a working agent after the newest client leaves", probe.returncode == 0)
    stop(second_agent)
    run_login_end(fixture, a1)

    if {"et", "etserver", "etterminal"} <= fixture.tools.keys():
        run_et(fixture)
    else:
        print("=== ET: skipped (et, etserver, or etterminal missing) ===")
    if "herdr" in fixture.tools:
        run_herdr(fixture)
    else:
        print("=== Herdr: skipped (herdr missing) ===")


def run_login_end(fixture, agent):
    """A detach ends the connection; a multiplexer that cannot start does not."""

    def clients():
        return set(fixture.tmux("list-clients", "-F", "#{client_tty}").split())

    def ended(pid):
        done, status = os.waitpid(pid, os.WNOHANG)
        return (os.waitstatus_to_exitcode(status),) if done else None

    print("=== how an ssh login ends ===")
    before = clients()
    pid = fixture.interactive(agent)
    new = wait_for(lambda: clients() - before)
    check("an ssh login opens the session", len(new) == 1, repr(new))
    for tty in new:
        fixture.tmux("detach-client", "-t", tty)
    status = wait_for(lambda: ended(pid))
    check("a detach closes the connection with status 0", status == (0,), repr(status))
    if not status:
        report_failure(fixture, pid)

    fixture.broken.touch()
    pid = fixture.interactive(agent)
    text = TRANSCRIPTS[pid][0]
    kept = wait_for(lambda: b"this is a plain shell" in text)
    check("a login whose tmux cannot start says so", bool(kept))
    os.write(fixture.clients[pid], b"echo LIVE$((40+2))\r")
    usable = wait_for(lambda: b"LIVE42" in text)
    check("that login is a usable shell", bool(usable))
    if not usable:
        report_failure(fixture, pid)
    os.write(fixture.clients[pid], b"exit\r")
    check("leaving that shell closes the connection", bool(wait_for(lambda: ended(pid))))
    fixture.broken.unlink()


def et_argv(fixture, agent, et_port, command):
    argv = [
        "et",
        "--serverfifo",
        str(fixture.router),
        "--terminal-path",
        f"etterminal --logdir={fixture.root}",
        "--logdir",
        str(fixture.root),
        "-f",
        "--ssh-socket",
        str(agent),
        "-c",
        command,
    ]
    for option in (
        f"Port={fixture.port}",
        "HostKeyAlias=fixture",
        f"UserKnownHostsFile={fixture.root / 'known_hosts'}",
        "GlobalKnownHostsFile=/dev/null",
        "StrictHostKeyChecking=yes",
        "BatchMode=yes",
        f"IdentityAgent={agent}",
        "ControlMaster=no",
        "ControlPath=none",
    ):
        argv += ["--ssh-option", option]
    return argv + [f"{fixture.user}@{LOOPBACK}:{et_port}"]


def wait_et(pid: int, ready: Callable[[], bool], stage: str) -> None:
    """Require an observation from the remote session, even for a successful exit."""

    def observed() -> bool:
        # Check the marker after waitpid so a fast command can finish and exit
        # between polls without being mistaken for a startup failure.
        done, status = os.waitpid(pid, os.WNOHANG)
        if ready():
            return True
        if done:
            output, reader = TRANSCRIPTS[pid]
            reader.join(timeout=1)
            tail = bytes(output[-1000:]).decode(errors="replace")
            code = os.waitstatus_to_exitcode(status)
            raise AssertionError(f"ET client exited {code} before {stage}. Output tail {tail!r}")
        return False

    if not wait_for(observed, 20):
        raise AssertionError(f"Timed out waiting for {stage} from ET client {pid}")


def run_et(fixture):
    print("=== ET ===")
    et_port = free_port()
    fixture.router = fixture.root / "et.sock"
    (fixture.root / "et.cfg").touch()
    fixture.spawn(
        [
            "etserver",
            "--cfgfile",
            str(fixture.root / "et.cfg"),
            "--bindip",
            LOOPBACK,
            "--port",
            str(et_port),
            "--serverfifo",
            str(fixture.router),
            "--logdir",
            str(fixture.root),
        ]
    )
    if not wait_for(lambda: fixture.router.exists() and listening(et_port), 10):
        check("etserver starts", False)
        return
    a3, _ = fixture.agent("a3")
    a4, _ = fixture.agent("a4")
    before = fixture.target()
    # A command typed into the ET login shell, as `et -c` does, with a link
    # that still answers: a login only repairs, so nothing moves.
    completed = fixture.root / "command-complete"
    pid = fixture.pty_spawn(et_argv(fixture, a4, et_port, f"sleep 3 && touch {completed}"))
    wait_et(pid, completed.is_file, "command completion")
    check(
        "an ET command session never moves a working link",
        fixture.target() == before,
        fixture.target(),
    )
    _kill(pid)
    # An ET login that runs ds attaches, so the link moves to ET's forwarded agent.
    pid = fixture.pty_spawn(et_argv(fixture, a3, et_port, "ds"))
    wait_et(pid, lambda: "et_forward_sock" in fixture.target(), "agent forwarding")
    moved = fixture.target()
    check(
        "ds over an ET login moves the link to ET's forwarded agent",
        "et_forward_sock" in moved,
        moved,
    )
    origin = fixture.home / ".local/state/ds/agent-link.origin"
    # The old SSH target was also forwarded. The new record follows the link swap.
    recorded = wait_for(lambda: origin.is_file() and origin.read_text() == f"{moved}\tforwarded\n")
    check("ET's forwarded agent is recorded as forwarded", recorded, moved)
    probe = subprocess.run(
        ["ssh-add", "-l"],
        env={**fixture.base_env(), "SSH_AUTH_SOCK": str(fixture.link)},
        capture_output=True,
        check=False,
    )
    check("the link reaches the ET client's agent", probe.returncode == 0)
    _kill(pid)


def run_herdr(fixture):
    print("=== Herdr through ds ===")
    a5, _ = fixture.agent("a5")
    session = fixture.herdr = f"al{os.getpid()}"
    pid = fixture.interactive(a5, command=f"exec ds --mux herdr :{session}")
    agent_link = fixture.home / f".config/herdr/sessions/{session}/herdr.sock.agent"
    anchored = wait_for(lambda: agent_link.is_symlink() and os.readlink(agent_link), 20)
    check(
        "a Herdr server started by ds records the stable link as its agent",
        anchored == str(fixture.link),
        f"{anchored!r}",
    )
    if anchored != str(fixture.link):
        sessions = fixture.home / ".config/herdr/sessions"
        print(
            "    session dirs:",
            [str(p) for p in sessions.glob("*/*")] if sessions.exists() else "none",
        )
    _kill(pid)


def main(run_case=run):
    sshd = find_sshd()
    missing = [
        t for t in ("ssh", "ssh-agent", "ssh-add", "ssh-keygen", "tmux") if not shutil.which(t)
    ]
    if not sshd or missing:
        print(
            f"agent-link-e2e: skipping (missing {', '.join(missing + ([] if sshd else ['sshd']))})"
        )
        return 0
    with supervise():
        stack = ExitStack()
        base = None
        try:
            with protected():
                base = Path(tempfile.mkdtemp(prefix="dsale.", dir="/tmp"))
            run_case(Fixture(stack, base), sshd)
        finally:
            with protected():
                stack.close()
                if base is not None:
                    shutil.rmtree(base)
    print(f"Results: {'FAILED ' + ', '.join(FAILURES) if FAILURES else 'all passed'}")
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.stdout.reconfigure(line_buffering=True)
    sys.exit(main())
