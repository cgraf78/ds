"""Inspect named Herdr Core sessions without allowing the CLI to start a core."""

from __future__ import annotations

import ctypes
import errno
import json
import os
import re
import socket
import stat
import struct
import subprocess
import sys
import time
from pathlib import Path
from typing import NamedTuple


def state_root() -> Path:
    """Use the Unix state location from Core's Paths::from_env."""
    home = Path(os.environ["HOME"])
    return Path(os.environ.get("XDG_STATE_HOME") or home / ".local/state") / "herdr-core"


def owned(path: Path, expected_type) -> bool:
    """Refuse aliases and filesystem objects that another account owns."""
    info = path.lstat()
    return expected_type(info.st_mode) and info.st_uid == os.getuid()


def rpc(connection: socket.socket, method: str, params: dict | None = None) -> dict:
    """Send one unframed JSON-RPC request on a connected core socket."""
    request = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}
    connection.sendall(json.dumps(request).encode() + b"\n")
    with connection.makefile("rb") as reader:
        reply = json.loads(reader.readline(1024 * 1024))
    if (
        not isinstance(reply, dict)
        or reply.get("id") != 1
        or not isinstance(reply.get("result"), dict)
    ):
        raise ValueError("invalid or unsuccessful Core reply")
    return reply["result"]


def state_identity(state: Path) -> str:
    """Read a persistent Core identity from owned, regular state files."""
    identity = state / "core.json"
    if not all(
        owned(path, check)
        for path, check in (
            (state, stat.S_ISDIR),
            (identity, stat.S_ISREG),
        )
    ):
        raise ValueError("untrusted Core state")
    core_id = json.loads(identity.read_text())["id"]
    if not isinstance(core_id, str) or not core_id:
        raise ValueError("invalid Core identity")
    return core_id


def connect_session(state: Path) -> tuple[socket.socket, Path, dict]:
    """Return a socket, endpoint and hello reply after verifying Core identity."""
    core_id = state_identity(state)
    endpoint = recorded_endpoint(state)
    if endpoint is None or not owned(endpoint, stat.S_ISSOCK):
        raise ValueError("invalid Core endpoint")
    connection = socket.socket(socket.AF_UNIX)
    try:
        connection.settimeout(0.5)
        connection.connect(str(endpoint))
        result = rpc(connection, "hello")
        if result["core"]["id"] != core_id:
            raise ValueError("Core identity mismatch")
    except BaseException:
        connection.close()
        raise
    return connection, endpoint, result


def default_endpoint(state: Path) -> Path:
    """Resolve the standard per-name endpoint without inherited socket overrides."""
    runtime = os.environ.get("XDG_RUNTIME_DIR")
    if not runtime:
        login_runtime = Path(f"/run/user/{os.getuid()}")
        if login_runtime.is_dir():
            runtime = login_runtime
    directory = Path(runtime) / "herdr-core" if runtime else state
    return (directory / f"{state.name}.sock").absolute()


def recorded_endpoint(state: Path) -> Path | None:
    """Read a potentially stopped core's endpoint without sending RPCs."""
    lock = state / "core.lock"
    if lock.is_symlink():
        raise ValueError("untrusted Core lock")
    if not lock.exists():
        return None
    if not owned(lock, stat.S_ISREG):
        raise ValueError("untrusted Core lock")
    endpoint = Path(lock.read_text())
    if not endpoint.is_absolute() or "\n" in str(endpoint):
        raise ValueError("invalid Core endpoint")
    return endpoint


def available(endpoint: Path) -> bool:
    """Only a missing or refused socket permits a new core to start."""
    if endpoint.is_symlink():
        return False
    if not endpoint.exists():
        return True
    if not owned(endpoint, stat.S_ISSOCK):
        return False
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(0.5)
        try:
            client.connect(str(endpoint))
        except (ConnectionRefusedError, FileNotFoundError):
            return True
        return False


def valid_name(name: str) -> bool:
    """Core trims names and disallows traversal and Windows reserved characters."""
    return (
        bool(name)
        and name == name.strip()
        and name not in (".", "..")
        and not any(ord(c) < 32 or ord(c) == 127 or c in '/\\:*?"<>|' for c in name)
    )


class ReleaseVersion(NamedTuple):
    """Ordered upstream version and fork revision (zero for official releases)."""

    base: tuple[int, int, int]
    followcat_revision: int


def release_version(value: str) -> ReleaseVersion | None:
    """Recognize official releases and numbered releases of the followcat fork."""
    match = re.fullmatch(
        r"([0-9]+)\.([0-9]+)\.([0-9]+)"
        r"(?:-followcat\.([1-9][0-9]*)|\+followcat\.([1-9][0-9]*)(?:\.local)?)?",
        value,
    )
    if match:
        major, minor, patch = map(int, match.groups()[:3])
        return ReleaseVersion((major, minor, patch), int(match[4] or match[5] or 0))
    return None


def release_of(binary: Path) -> str:
    """Get the version from the exact executable without contacting any Core."""
    result = subprocess.run([binary, "--version"], capture_output=True, text=True, timeout=10)
    prefix, _, version = result.stdout.strip().partition(" ")
    if result.returncode or prefix != "hc" or release_version(version) is None:
        raise ValueError("expected an executable hc with an official or followcat release version")
    return version


def peer_pid(connection: socket.socket) -> int:
    """Get the peer's process and user from the OS, independently of RPC."""
    integer = struct.Struct("=i")
    if sys.platform.startswith("linux"):
        credentials = struct.Struct("=iii")
        pid, uid, _ = credentials.unpack(
            connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, credentials.size)
        )
    elif sys.platform == "darwin":
        # macOS sys/un.h: SOL_LOCAL=0, LOCAL_PEERPID=2. getpeereid supplies the uid.
        (pid,) = integer.unpack(connection.getsockopt(0, 2, integer.size))
        getpeereid = ctypes.CDLL(None, use_errno=True).getpeereid
        getpeereid.argtypes = [
            ctypes.c_int,
            ctypes.POINTER(ctypes.c_uint),
            ctypes.POINTER(ctypes.c_uint),
        ]
        getpeereid.restype = ctypes.c_int
        user, group = ctypes.c_uint(), ctypes.c_uint()
        if getpeereid(connection.fileno(), ctypes.byref(user), ctypes.byref(group)) != 0:
            raise OSError("cannot verify Core peer credentials")
        uid = user.value
    else:
        raise ValueError("Core process verification is unavailable on this platform")
    if uid != os.getuid() or pid <= 1:
        raise ValueError("untrusted Core peer credentials")
    return pid


def managed_process(pid: int, binary: Path, *, installed: bool = False) -> bool:
    """Check the executable itself, including an old Linux image replaced on disk."""
    if sys.platform.startswith("linux"):
        executable = Path("/proc") / str(pid) / "exe"
        running = os.readlink(executable)
        if running == str(binary):
            return not installed or executable.samefile(binary)
        # Linux appends this marker to an unlinked executable. Check its
        # link count too, since a different live file could bear that name.
        return (
            not installed and running == f"{binary} (deleted)" and executable.stat().st_nlink == 0
        )
    if sys.platform == "darwin":
        # proc_pidpath exposes the executable's path, not argv[0]. A replaced
        # image may no longer have a vnode path; the kernel-recorded exec path
        # is an additional source of evidence for the old process only.
        proc_pidpath = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True).proc_pidpath
        proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint]
        proc_pidpath.restype = ctypes.c_int
        buffer = ctypes.create_string_buffer(4096)
        if proc_pidpath(pid, buffer, len(buffer)) <= 0:
            if not installed and ctypes.get_errno() == errno.ENOENT:
                return darwin_exec_path(pid) == str(binary)
            raise OSError("cannot verify Core executable path")
        return os.fsdecode(buffer.value) == str(binary)
    raise ValueError("Core process verification is unavailable on this platform")


def darwin_exec_path(pid: int) -> str:
    """Read the exec path recorded by KERN_PROCARGS2, before the argv array."""
    sysctl = ctypes.CDLL(None, use_errno=True).sysctl
    sysctl.restype = ctypes.c_int
    sysctl.argtypes = [
        ctypes.POINTER(ctypes.c_int),
        ctypes.c_uint,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_size_t),
        ctypes.c_void_p,
        ctypes.c_size_t,
    ]
    mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
    size = ctypes.c_size_t(os.sysconf("SC_ARG_MAX"))
    buffer = ctypes.create_string_buffer(size.value)
    if sysctl(mib, 3, buffer, ctypes.byref(size), None, 0) != 0:
        raise OSError("cannot verify the recorded Core exec path")
    # The leading argc is followed by the exec path, NUL padding, then argv.
    # Do not treat any argv entry as the executable's identity.
    integer_size = struct.calcsize("=i")
    value, nul, _ = buffer[integer_size : size.value].partition(b"\0")
    if not nul or not value.startswith(b"/"):
        raise ValueError("invalid recorded Core exec path")
    return os.fsdecode(value)


def check_status(connection: socket.socket, hello: dict) -> int:
    """Require the status and hello replies to describe the actual local peer."""
    status = rpc(connection, "server.status")
    pid = peer_pid(connection)
    if (
        status["core"]["id"] != hello["core"]["id"]
        or status["version"] != hello["version"]
        or status["pid"] != pid
    ):
        raise ValueError("Core status does not match the verified peer")
    return pid


def executable_identity(binary: Path) -> tuple[int, int, int, int]:
    """Detect a conflicting installer replacing the managed binary during handoff."""
    info = binary.stat()
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns


def wait_restart(connection: socket.socket) -> None:
    """Only an acknowledged Core restart followed by disconnect permits startup."""
    connection.settimeout(30)
    if rpc(connection, "server.restart").get("stopped") is not True:
        raise ValueError("Core did not acknowledge restart")
    deadline = time.monotonic() + 30
    while (remaining := deadline - time.monotonic()) > 0:
        connection.settimeout(remaining)
        if not connection.recv(1024):
            return
    raise TimeoutError("Core did not disconnect after acknowledging restart")


def start_replacement(binary: Path, state: Path, endpoint: Path) -> None:
    """Use the CLI's implicit startup path after a verified restart, like hc update."""
    env = os.environ.copy()
    for variable in (
        "HC_TERMINAL_ID",
        "HC_TERMINAL_SOCKET",
        "HC_SCOPE",
        "TMUX",
        "TMUX_PANE",
        "HERDR_ENV",
        "HERDR_PANE_ID",
        "HERDR_SESSION",
        "HERDR_SOCKET_PATH",
    ):
        env.pop(variable, None)
    env.update(HC_SESSION=state.name, HC_SOCKET=str(endpoint))
    result = subprocess.run(
        [binary, "server", "status", "--json"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        timeout=60,
    )
    if result.returncode:
        raise ValueError("replacement Core startup failed; use the installed hc to reconnect")


def restart_session(
    state: Path,
    binary: Path,
    version: str,
    identity: tuple[int, int, int, int],
    *,
    switch_channel: bool = False,
) -> None:
    """Upgrade one named running Core only after authenticating its existing connection."""
    try:
        connection, endpoint, hello = connect_session(state)
    except (FileNotFoundError, ConnectionRefusedError):
        # State files and stale sockets can outlive a stopped Core.
        return
    with connection:
        previous = hello.get("version")
        current = release_version(previous) if isinstance(previous, str) else None
        desired = release_version(version)
        if current is None or desired is None:
            return
        current_is_fork = bool(current.followcat_revision)
        desired_is_fork = bool(desired.followcat_revision)
        different_channel = current_is_fork != desired_is_fork or previous.endswith(
            ".local"
        ) != version.endswith(".local")
        metadata_upgrade = "-followcat." in previous and "+followcat." in version
        metadata_downgrade = (
            current.base == desired.base and "+followcat." in previous and "-followcat." in version
        )
        # Treat the legacy and metadata spellings as one upstream fork channel.
        # The .local metadata marker identifies an independently published build.
        # At an equal revision only the move to metadata is an in-channel upgrade.
        # Preserve stable SemVer precedence until the upstream version advances.
        if different_channel and not switch_channel:
            return
        if not different_channel and (
            current > desired or metadata_downgrade or (current == desired and not metadata_upgrade)
        ):
            return
        old_pid = check_status(connection, hello)
        if not managed_process(old_pid, binary):
            return
        if different_channel and desired.base < current.base:
            raise ValueError(
                f"cannot switch Core channel from {previous} to {version}: "
                "upstream version would decrease"
            )
        if different_channel and current_is_fork and desired_is_fork:
            if desired < current:
                raise ValueError(
                    f"cannot switch Core channel from {previous} to {version}: "
                    "fork revision would decrease"
                )
            if metadata_downgrade:
                raise ValueError(
                    f"cannot switch Core channel from {previous} to {version}: "
                    "fork version format would regress"
                )
        if hello.get("generation") != 1 or "server.restart" not in hello.get("methods", ()):
            raise ValueError("Core does not advertise a supported restart protocol")
        core_id = hello["core"]["id"]
        if executable_identity(binary) != identity:
            raise ValueError("installed hc changed during the update")
        if state_identity(state) != core_id or recorded_endpoint(state) != endpoint:
            raise ValueError("Core state changed before restart")
        wait_restart(connection)

    # The old connection acknowledged a planned handoff. Do not start a
    # different session if its persistent state or recorded endpoint changed.
    if state_identity(state) != core_id or recorded_endpoint(state) != endpoint:
        raise ValueError("Core state changed during restart")
    if executable_identity(binary) != identity:
        raise ValueError("installed hc changed during the restart")
    if endpoint.is_symlink() or (endpoint.exists() and not owned(endpoint, stat.S_ISSOCK)):
        raise ValueError("Core endpoint changed during restart")
    start_replacement(binary, state, endpoint)
    connection, replacement, hello = connect_session(state)
    with connection:
        new_pid = check_status(connection, hello)
        if (
            hello["core"]["id"] != core_id
            or replacement != endpoint
            or hello.get("version") != version
            or new_pid == old_pid
            or not managed_process(new_pid, binary, installed=True)
            or executable_identity(binary) != identity
        ):
            raise ValueError("replacement Core identity, version or executable did not match")
    print(f"restarted Herdr Core session {state.name!r}: {previous} -> {version}")


def restart_older(root: Path, requested: Path, *, switch_channel: bool = False) -> int:
    """Reconcile active local sessions with an already installed release."""
    if not requested.is_absolute():
        raise ValueError("expected an absolute hc executable path")
    binary = requested.resolve(strict=True)
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError("expected an executable hc binary")
    identity = executable_identity(binary)
    version = release_of(binary)
    if not root.exists():
        return 0
    if not root.is_absolute() or not owned(root, stat.S_ISDIR):
        raise ValueError("untrusted Core state root")
    failed = False
    for state in sorted(root.iterdir()):
        if not valid_name(state.name) or state.is_symlink() or not state.is_dir():
            continue
        # A state with no reachable listener is an inactive session. Avoid
        # using native status as an inventory query, which can start one.
        try:
            endpoint = recorded_endpoint(state)
            if endpoint is None or not endpoint.exists():
                continue
            restart_session(state, binary, version, identity, switch_channel=switch_channel)
        except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError) as error:
            print(f"ds: cannot upgrade Core session {state.name!r}: {error}", file=sys.stderr)
            failed = True
    return int(failed)


def main() -> int:
    """Query all active named cores, or one exact name and optional terminal."""
    action, *args = sys.argv[1:]
    root = state_root()
    if action == "restart-older":
        try:
            if not args or args[1:] not in ([], ["--switch-channel"]):
                raise ValueError("expected a Core executable and optional --switch-channel")
            return restart_older(root, Path(args[0]), switch_channel=len(args) == 2)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            print(f"ds: cannot upgrade Core sessions: {error}", file=sys.stderr)
            return 1
    if action == "names":
        if not root.is_dir():
            return 0
        deadline = time.monotonic() + 1.5
        for state in sorted(root.iterdir()):
            if time.monotonic() >= deadline:
                print("ds: Core session inventory timed out", file=sys.stderr)
                return 1
            if not valid_name(state.name):
                continue
            try:
                connection, _, _ = connect_session(state)
            except (OSError, ValueError, KeyError, TypeError):
                continue
            connection.close()
            print(state.name)
        return 0
    name = args[0]
    if not valid_name(name):
        return 1
    state = root / name
    if state.is_symlink():
        return 1
    # Case-insensitive filesystems must still use the exact spelling.
    if state.exists():
        names = {entry.name for entry in root.iterdir()}
        if name not in names:
            return 1
    if action == "new":
        # A socket managed by someone else can make Core's CLI report a
        # successful start for the wrong session. Only use fresh or stale
        # standard endpoints here, and ignore shared config socket overrides.
        endpoint = default_endpoint(state)
        if state.exists() and not owned(state, stat.S_ISDIR):
            return 1
        recorded = recorded_endpoint(state)
        if not available(endpoint) or (
            recorded is not None and recorded != endpoint and not available(recorded)
        ):
            return 1
        print(endpoint)
        return 0
    connection, endpoint, _ = connect_session(state)
    with connection:
        if action == "socket":
            print(endpoint)
        elif action == "current":
            terminal_id, terminal_socket = args[1:]
            if str(endpoint) != terminal_socket or not re.fullmatch(
                r"t[1-9][0-9bcdfghjkmnpqrstvwxyz]*", terminal_id
            ):
                return 1
            terminal = rpc(connection, "terminal.get", {"terminal": terminal_id})
            pid = terminal.get("pid")
            if (
                type(pid) is not int
                or pid <= 1
                or terminal.get("state") != "live"
                or terminal.get("address") != terminal_id
            ):
                return 1
            print(pid)
        elif action == "stop":
            connection.settimeout(15)
            answer = rpc(connection, "server.stop")
            if not answer.get("stopped"):
                return 1
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline:
                if not connection.recv(1024):
                    return 0
            return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, TypeError):
        sys.exit(1)
