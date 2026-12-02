"""Paste a real X11 PNG into a native Herdr attach through a private ET link."""

from __future__ import annotations

import argparse
import base64
import ctypes
import json
import os
import pwd
import secrets
import shlex
import signal
import socket
import subprocess
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path

LOOPBACK = "127.0.0.1"
SESSION = "screenshot"
PR_SET_CHILD_SUBREAPER = 36
DS = Path(__file__).resolve().parents[1] / "bin/ds"
PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
)
WEZTERM_CONFIG = """
local wezterm = require 'wezterm'
local lib = assert(os.getenv 'TEST_TERMNAV')
local routes = dofile(lib .. '/link-routes.lua').new(wezterm, {})
local paste = dofile(lib .. '/paste-image.lua').new(wezterm, { routes = routes })
local root = assert(os.getenv 'TEST_ROOT')

-- The same action_callback the dotfiles bind to the paste gesture, driven by
-- a file rather than window-manager focus or timing-sensitive desktop clicks.
local function poll()
  local window = wezterm.gui.gui_windows()[1]
  local pane = window and window:active_pane()
  if pane and pane:get_lines_as_text(200):find('Screenshot-fixture', 1, true) then
    assert(io.open(root .. '/ready', 'w')):close()
    local request = io.open(root .. '/gesture', 'r')
    if request then
      local input = request:read('*a')
      request:close()
      if input == 'paste' then
        window:perform_action(paste:paste_action(), pane)
      else
        pane:send_text(input)
      end
      os.remove(root .. '/gesture')
    end
  end
  wezterm.time.call_after(0.1, poll)
end
if wezterm.gui then wezterm.time.call_after(0.1, poll) end
return {
  enable_wayland = false,
  front_end = 'Software',
  enable_kitty_keyboard = true,
  enable_tab_bar = false,
  initial_rows = 34,
  initial_cols = 120,
  font = wezterm.font(os.getenv 'TEST_FONT' or 'DejaVu Sans Mono'),
}
"""


def wait(label, predicate, *children, seconds=20):
    """Bound startup and user-visible observations, failing early on a dead child."""
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        for name, child in children:
            if (status := child.poll()) is not None:
                raise AssertionError(f"{name} exited {status} while waiting for {label}")
        if result := predicate():
            return result
        time.sleep(0.05)
    raise AssertionError(f"Timed out waiting for {label}")


def stop(child):
    """Stop only this test's group, including proxy and SSH descendants."""
    if child.returncode is not None:
        return  # The leader was already reaped. Adopted descendants are reaped separately.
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


def reap():
    """Reap adopted fixture children, including processes that opened their own PTY session."""
    pid = os.getpid()
    children = Path(f"/proc/self/task/{pid}/children")
    for sig in (signal.SIGTERM, signal.SIGKILL):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            # /proc can omit a live child if a sibling exits during the read.
            # Only waitpid's ECHILD establishes that the fixture is clean.
            try:
                if os.waitpid(-1, os.WNOHANG)[0]:
                    continue
            except ChildProcessError:
                return
            owned = [int(value) for value in children.read_text().split()]
            for child in owned:
                try:
                    os.kill(child, sig)
                except ProcessLookupError:
                    pass
            time.sleep(0.02)
    raise AssertionError("Could not reap test-owned descendants")


def free_ports(count):
    """Reserve the ports together so this fixture never selects a duplicate."""
    with ExitStack() as stack:
        sockets = [stack.enter_context(socket.socket()) for _ in range(count)]
        for listener in sockets:
            listener.bind((LOOPBACK, 0))
        return [listener.getsockname()[1] for listener in sockets]


def listening(port):
    """Probe only a fixture-owned loopback address."""
    try:
        with socket.create_connection((LOOPBACK, port), timeout=0.1):
            return True
    except OSError:
        return False


def executable(path, source):
    path.write_text(source)
    path.chmod(0o700)


def environment(root, herdr, user):
    """Use separate client/server homes, including Herdr sockets and assets."""
    env = {
        "PATH": f"{root / 'bin'}:/usr/bin:/bin",
        "USER": user,
        "SHELL": "/bin/bash",
        "ET_NO_TELEMETRY": "1",
    }
    for key, subdir in {
        "HOME": "home",
        "ZDOTDIR": "home",
        "XDG_CONFIG_HOME": "config",
        "XDG_DATA_HOME": "data",
        "XDG_CACHE_HOME": "cache",
        "XDG_STATE_HOME": "state",
        "XDG_RUNTIME_DIR": "run",
        "TMPDIR": "tmp",
    }.items():
        path = root / subdir
        path.mkdir(parents=True, exist_ok=True, mode=0o700)
        env[key] = str(path)
    (root / "bin").mkdir()
    (root / "bin/herdr").symlink_to(herdr)
    config = root / "config/herdr/config.toml"
    config.parent.mkdir()
    config.write_text(
        "onboarding = false\n[remote]\nmanage_ssh_config = false\n"
        "[update]\nmanifest_check = false\nversion_check = false\n"
    )
    return env


def ssh_configs(root, remote, user, port):
    """Create an SSH island with exact keys, no agent, and a private login environment."""
    for key in ("host", "key"):
        subprocess.run(
            ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", root / key],
            check=True,
            timeout=10,
        )
    (root / "known_hosts").write_text(f"fixture {(root / 'host.pub').read_text()}")
    login = root / "login"
    executable(
        login,
        '#!/bin/sh\ncd "$HOME" || exit 1\nexec /bin/sh -c "$SSH_ORIGINAL_COMMAND"\n',
    )
    sshd = root / "sshd_config"
    sshd.write_text(
        f"ListenAddress {LOOPBACK}\nPort {port}\nPidFile {root / 'sshd.pid'}\n"
        f"HostKey {root / 'host'}\nAuthorizedKeysFile {root / 'key.pub'}\nAllowUsers {user}\n"
        "UsePAM no\nStrictModes no\nAuthenticationMethods publickey\n"
        "PermitUserRC no\nDisableForwarding yes\n"
        f"ForceCommand {login}\n"
        "SetEnv " + " ".join(f"{name}={value}" for name, value in remote.items()) + "\n"
    )
    options = (
        f"HostName {LOOPBACK}\nPort {port}\nUser {user}\nHostKeyAlias fixture\n"
        f"IdentityFile {root / 'key'}\nUserKnownHostsFile {root / 'known_hosts'}\n"
        "BatchMode yes\nIdentityAgent none\nIdentitiesOnly yes\nStrictHostKeyChecking yes\n"
        "GlobalKnownHostsFile /dev/null\nUpdateHostKeys no\n"
    )
    (root / "outer-ssh").write_text(options)
    return sshd, options


def run_case(root, args, route):
    """Prove the same DS attachment pastes after losing and regaining ET transport."""
    user = pwd.getpwuid(os.getuid()).pw_name
    local = environment(root / "local", args.herdr, user)
    remote = environment(root / "remote", args.herdr, user)
    local.update(
        LIBGL_ALWAYS_SOFTWARE="1",
        TEST_ROOT=str(root),
        TEST_TERMNAV=str(args.termnav),
    )
    if "TEST_FONT" in os.environ:
        local["TEST_FONT"] = os.environ["TEST_FONT"]
    ssh_port, et_port, edge_port, forward_port = free_ports(4)
    sshd, ssh_options = ssh_configs(root, remote, user, ssh_port)
    router = root / "et.sock"
    (root / "et.cfg").touch()
    et = [
        args.et_bin / "et",
        "-F",
        root / "outer-ssh",
        "--port",
        str(edge_port),
        "--no-persist",
        "--close-on-hangup",
        "--keepalive",
        "1",
        "--logdir",
        root,
        "--serverfifo",
        router,
        "--terminal-path",
        f"{args.et_bin / 'etterminal'} --logdir={root}",
    ]
    herdr = [args.herdr, "--session", SESSION]

    def remote_call(*cmd):
        return subprocess.check_output([*herdr, *cmd], env=remote, cwd=remote["HOME"], timeout=5)

    with ExitStack() as stack:

        def launch(name, cmd, env, *, owner=stack, pass_fds=()):
            with (root / f"{name}.log").open("ab") as log:
                child = subprocess.Popen(
                    cmd,
                    env=env,
                    cwd=env["HOME"],
                    start_new_session=True,
                    stdin=subprocess.DEVNULL,
                    stdout=log,
                    stderr=log,
                    pass_fds=pass_fds,
                )
            owner.callback(stop, child)
            return name, child

        ssh = launch("sshd", [args.sshd, "-D", "-e", "-f", sshd], remote)
        wait("SSH listener", lambda: listening(ssh_port), ssh)
        etserver = launch(
            "etserver",
            [
                args.et_bin / "etserver",
                "--cfgfile",
                root / "et.cfg",
                "--bindip",
                LOOPBACK,
                "--port",
                str(et_port),
                "--serverfifo",
                router,
                "--logdir",
                root,
            ],
            remote,
        )
        wait("ET listener", lambda: router.is_socket() and listening(et_port), etserver)

        edge_owner = stack.enter_context(ExitStack())

        def start_edge(generation):
            name = f"edge-{generation}"
            edge_log = root / f"{name}.log"
            edge = launch(
                name,
                [
                    "socat",
                    "-d",
                    "-d",
                    f"TCP4-LISTEN:{edge_port},bind={LOOPBACK},reuseaddr,fork",
                    f"TCP4:{LOOPBACK}:{et_port}",
                ],
                local,
                owner=edge_owner,
            )
            # Do not probe this listener. Only ET should ever cause socat to
            # report an accepted connection.
            wait("ET edge", lambda: "listening on" in edge_log.read_text(), edge)
            return edge, edge_log

        start_edge("initial")
        if route == "stdio":
            proxy = [*et, "-W", f"{LOOPBACK}:{ssh_port}", f"{user}@{LOOPBACK}"]
        else:
            # Same loopback forwarding shape as ET clients without -W.
            forward = launch(
                "forward",
                [
                    *et,
                    "-N",
                    "--tunnel",
                    f"{forward_port}:{ssh_port}",
                    f"{user}@{LOOPBACK}",
                ],
                local,
            )
            wait("ET loopback forward", lambda: listening(forward_port), forward)
            proxy = ["nc", LOOPBACK, str(forward_port)]
        (root / "inner-ssh").write_text(
            f"{ssh_options}ProxyCommand {shlex.join(map(str, proxy))}\n"
        )
        trace = root / "ssh-invocations"
        # Native Herdr uses OpenSSH normally. Inject only the fixture config
        # and count calls so a new bridge cannot masquerade as ET recovery.
        executable(
            root / "local/bin/ssh",
            f'#!/bin/sh\nprintf ".\\n" >> {trace}\n'
            f'exec /usr/bin/ssh -F {root / "inner-ssh"} "$@"\n',
        )

        service = launch("herdr", [*herdr, "server"], remote)
        sock = root / f"remote/config/herdr/sessions/{SESSION}/herdr.sock"
        wait("remote Herdr socket", sock.is_socket, service)
        workspace = json.loads(
            remote_call("workspace", "create", "--label", "Screenshot-fixture", "--focus")
        )
        pane_id = workspace["result"]["root_pane"]["pane_id"]

        # Ignore the caller's display and clipboard. Xvfb chooses an unused
        # display and listens only on a local socket protected by this cookie.
        cookie = secrets.token_hex(16)
        authority = root / "xauthority"
        authority.touch(mode=0o600)

        def add_cookie(display):
            subprocess.run(
                ["xauth", "-f", authority, "source", "-"],
                input=f"add {display} MIT-MAGIC-COOKIE-1 {cookie}\n",
                text=True,
                check=True,
                env=local,
                timeout=5,
            )

        # Xvfb loads the secret independent of the display number. Once it has
        # picked a number, publish a matching client-side authority record.
        add_cookie(":65534")
        display_file = root / "display"
        with display_file.open("wb") as output:
            fd = output.fileno()
            xvfb = launch(
                "xvfb",
                [
                    "Xvfb",
                    "-displayfd",
                    str(fd),
                    "-screen",
                    "0",
                    "1280x900x24",
                    "-nolisten",
                    "tcp",
                    "-auth",
                    authority,
                ],
                local,
                pass_fds=(fd,),
            )
        display = wait("private Xvfb display", lambda: display_file.read_text().strip(), xvfb)
        local.update(DISPLAY=f":{display}", XAUTHORITY=str(authority))
        add_cookie(local["DISPLAY"])

        fixture = root / "fixture.png"
        fixture.write_bytes(PNG)
        clipboard = ["xclip", "-selection", "clipboard", "-t", "image/png"]
        clip = launch("xclip", [*clipboard, "-i", "-quiet", fixture], local)

        def clipboard_ready():
            sample = subprocess.run(
                [*clipboard, "-o"],
                check=False,
                env=local,
                capture_output=True,
                timeout=3,
            )
            return sample.returncode == 0 and sample.stdout == PNG

        wait("X11 PNG clipboard", clipboard_ready, clip)
        lua = root / "wezterm.lua"
        lua.write_text(WEZTERM_CONFIG)
        gui = launch(
            "wezterm",
            [
                args.wezterm_gui,
                "--config-file",
                lua,
                "start",
                "--always-new-process",
                "--",
                DS,
                "--mux",
                "herdr",
                SESSION,
                "@fixture.invalid",
                "-c",
                "herdr-remote",
            ],
            local,
        )
        wait("the remote workspace in WezTerm", (root / "ready").is_file, gui, service)
        calls = trace.read_bytes()
        assert calls, "ds did not open a real SSH bridge"

        def input_text(value):
            pending = root / "pending"
            pending.write_text(value)
            pending.rename(root / "gesture")

        def pane():
            return remote_call("pane", "read", pane_id).replace(b"\n", b"")

        # Keep the edge cut until new input has been dispatched and is known
        # not to have reached the remote pane. No guessed recovery sleep.
        edge_owner.close()
        assert not listening(edge_port), "ET edge was not interrupted"
        marker = "et_recovered"
        input_text(marker)
        wait(
            "post-cut input dispatched in WezTerm",
            lambda: not (root / "gesture").exists(),
            gui,
        )
        assert marker.encode() not in pane(), "input bypassed the interrupted ET edge"
        edge, edge_log = start_edge("recovered")
        wait(
            "a new ET connection accepted by the replacement edge",
            lambda: "starting data transfer loop" in edge_log.read_text(),
            edge,
            gui,
        )
        wait(
            "new input in the same pane after ET reconnect",
            lambda: marker.encode() in pane(),
            gui,
            service,
        )
        input_text("paste")

        def pasted():
            for path in (root / "remote").rglob("*.png"):
                if path.read_bytes() == PNG and os.fsencode(path) in pane():
                    return path
            return None

        wait(
            "byte-identical remote PNG and its path in the pane",
            pasted,
            gui,
            service,
            clip,
        )
        assert not list((root / "local").rglob("*.png")), "the client saved a local PNG"
        assert trace.read_bytes() == calls, "recovery opened another OpenSSH bridge"
        print(
            f"PASS {route}: WezTerm paste over ds after ET recovery, exact remote PNG and path",
            flush=True,
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("herdr", "wezterm-gui", "et-bin", "termnav", "sshd"):
        parser.add_argument(f"--{name}", type=lambda value: Path(value).resolve(), required=True)
    args = parser.parse_args()
    # Linux reparents orphaned grandchildren here instead of to init, so the
    # fixture can clean up PTY and SSH children that leave their original group.
    if ctypes.CDLL(None, use_errno=True).prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))
    for route in ("stdio", "forward"):
        # Keep Unix socket paths short even when the runner workspace is long.
        with tempfile.TemporaryDirectory(prefix="ds-paste-", dir="/tmp") as directory:
            root = Path(directory)
            try:
                run_case(root, args, route)
            except Exception:
                # ET carries an ephemeral authentication secret, so avoid
                # printing ET or ssh bootstrap traffic even on failure.
                for name in (
                    "sshd",
                    "herdr",
                    "wezterm",
                    "xvfb",
                    "xclip",
                    "edge-initial",
                    "edge-recovered",
                ):
                    log = root / f"{name}.log"
                    if log.is_file():
                        print(
                            f"{name}:\n{log.read_text(errors='replace')[-2000:]}",
                            flush=True,
                        )
                raise
            finally:
                reap()


if __name__ == "__main__":

    def terminate(signum, _frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, terminate)
    main()
