"""Expose selected executables without adding user directories to a fixture PATH."""

from __future__ import annotations

import os
import shlex
from pathlib import Path


def tool_path(bin_dir: Path, tools: dict[str, Path], system_path: str = "") -> str:
    """Keep native tools on PATH and invoke scripts at their original location."""
    dirs = []
    for name, source in tools.items():
        # Preserve the spelling used to invoke an installed symlink.
        source = source.absolute()
        with source.open("rb") as program:
            script = program.read(2) == b"#!"
        if not script:
            (bin_dir / name).symlink_to(source)
            continue

        # A wrapper may look up helpers beside $0, then search PATH for the
        # underlying executable. Remove just its own entries, keeping other
        # fixture tools (especially ssh and tmux) available to nested calls.
        directory = bin_dir / f"{name}.d"
        directory.mkdir()
        dirs.append(str(directory))
        shim = directory / name
        shim.write_text(
            "#!/bin/sh\n"
            "set -f\nIFS=:\nsearch=\n"
            "for dir in $PATH; do\n"
            f'  case "$dir" in "${{0%/*}}"|{shlex.quote(str(source.parent))}) continue ;; esac\n'
            "  search=${search:+$search:}$dir\n"
            "done\n"
            f'PATH=$search exec {shlex.quote(str(source))} "$@"\n'
        )
        shim.chmod(0o700)
    dirs.append(str(bin_dir))
    if system_path:
        dirs.append(system_path)
    return os.pathsep.join(dirs)
