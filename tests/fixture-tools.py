"""Exercise PATH lookup and ET startup with a private wrapper script."""

from __future__ import annotations

import os
import runpy
import shutil
import subprocess
import tempfile
import unittest
from contextlib import ExitStack
from pathlib import Path
from unittest.mock import patch

import clean_env  # noqa: F401
from fixture_processes import FixtureCase, protected, run_tests

E2E = runpy.run_path(str(Path(__file__).with_name("agent-link-e2e.py")))


@unittest.skipUnless(shutil.which("tmux") and shutil.which("ssh-keygen"), "missing fixture tools")
class Tools(FixtureCase):
    """The fixture must preserve a wrapper's location but isolate its environment."""

    @protected()
    def setUp(self) -> None:
        stack = ExitStack()
        self.addCleanup(stack.close)
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(dir="/tmp")))
        tools = root / "user's tools"
        tools.mkdir()
        self.wrapper = tools / "et"
        self.wrapper.write_text('#!/bin/sh\n. "${0%/*}/helper"\n')
        self.wrapper.chmod(0o700)
        self.helper = tools / "helper"
        self.fixture = E2E["Fixture"](stack, root)
        with patch.dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}"):
            self.fixture.setup()

    def test_sibling_helper_and_private_path(self) -> None:
        # Put a real second command after the wrapper, independent of whether
        # ET is installed. A second visit to the wrapper is a recursion bug.
        self.helper.write_text(
            'test -z "$DELEGATED" || exit 91\nexport DELEGATED=yes\nexec et "$@"\n'
        )
        downstream = self.fixture.root / "downstream"
        downstream.mkdir()
        client = downstream / "et"
        client.write_text(
            '#!/bin/sh\ntest "$DELEGATED" = yes || exit 92\n'
            'printf \'%s\\n\' "$HOME" "$@" "$(command -v tmux)" "$PATH"\n'
        )
        client.chmod(0o700)
        env = self.fixture.base_env()
        env["PATH"] = env["PATH"].replace(
            f"{self.fixture.bin}:", f"{self.fixture.bin}:{downstream}:"
        )
        result = subprocess.run(
            ["et", "two words", "$literal"],
            env=env,
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        *args, path = result.stdout.splitlines()
        self.assertEqual(
            args, [str(self.fixture.home), "two words", "$literal", str(self.fixture.bin / "tmux")]
        )
        self.assertNotIn(str(self.wrapper.parent), path.split(os.pathsep))
        self.assertEqual(shutil.which("et", path=path), str(client))

    def test_early_exit_reports_status_and_output(self) -> None:
        self.helper.write_text("echo 'startup failed' >&2\nexit 37\n")
        pid = self.fixture.pty_spawn(["et"])
        with self.assertRaisesRegex(AssertionError, "ET client exited.*37.*startup failed"):
            E2E["wait_et"](pid, lambda: False, "command")

    def test_exit_zero_without_running_command_is_a_failure(self) -> None:
        self.helper.write_text("exit 0\n")
        pid = self.fixture.pty_spawn(["et"])
        with self.assertRaisesRegex(AssertionError, "ET client exited.*0"):
            E2E["wait_et"](pid, lambda: False, "command")


if __name__ == "__main__":
    run_tests()
