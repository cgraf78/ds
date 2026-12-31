"""Inspect named Herdr Core sessions without allowing the CLI to start a core."""

from __future__ import annotations

import json
import os
import re
import socket
import stat
import sys
import time
from pathlib import Path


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


def main() -> int:
    """Query all active named cores, or one exact name and optional terminal."""
    action, *args = sys.argv[1:]
    root = state_root()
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
