"""Label the auto-created home workspace in a fresh DS Herdr session."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time


def query(*args: str) -> dict[str, object] | None:
    """Bound even a call whose server accepts connections but never answers."""
    try:
        result = subprocess.run(["herdr", *args], stdout=subprocess.PIPE, check=True, timeout=1)
        payload = json.loads(result.stdout)
        return payload if isinstance(payload, dict) else None
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def is_new(session: str) -> bool:
    """Treat stopped sessions as existing so their saved labels stay intact."""
    result = query("session", "list", "--json")
    sessions = result.get("sessions") if result is not None else None
    return isinstance(sessions, list) and all(
        isinstance(row, dict) and isinstance(row.get("name"), str) and row["name"] != session
        for row in sessions
    )


def label_home_workspace(session: str, attach_pid: int) -> None:
    """Wait only for the initial layout while the native attachment is alive."""
    # Herdr itself owns server startup and may wait up to 15 seconds for it.
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        os.kill(attach_pid, 0)
        result = query("--session", session, "workspace", "list")
        if result is None:
            time.sleep(0.1)
            continue
        layout = result.get("result")
        workspaces = layout.get("workspaces") if isinstance(layout, dict) else None
        if isinstance(workspaces, list) and len(workspaces) == 1:
            workspace = workspaces[0]
            if isinstance(workspace, dict) and workspace.get("label") == "~":
                workspace_id = workspace.get("workspace_id")
                if isinstance(workspace_id, str) and re.fullmatch(r"w[0-9]+", workspace_id):
                    # Recheck after the API call in case attach just failed.
                    os.kill(attach_pid, 0)
                    query("--session", session, "workspace", "rename", workspace_id, session)
        return


def main() -> int:
    """Keep cosmetic initialization independent of attachment success."""
    operation, session, *args = sys.argv[1:]
    if operation == "new":
        return 0 if is_new(session) else 1
    try:
        label_home_workspace(session, int(args[0]))
    except ProcessLookupError:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
