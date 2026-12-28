"""Verify native Herdr remote dispatch without a desktop or live SSH host."""

from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import clean_env  # noqa: F401
from fixture_processes import FixtureCase, run_tests
from fixture_tools import tool_path

DS = Path(__file__).resolve().parents[1] / "bin" / "ds"
PTY_LOGIN = Path(__file__).with_name("pty-login.py")
ATTACH = ("--mux", "herdr", "host.example", "-c", "herdr-remote")
NATIVE_ARGS = ["--remote", "host.example", "--session", "ds"]


class NativeRemote(FixtureCase):
    """Use a closed PATH so an unexpected client cannot reach a live session."""

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory(prefix="ds-herdr-remote-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.bin = self.root / "bin"
        self.config = self.root / "config/ds"
        self.bin.mkdir()
        self.config.mkdir(parents=True)
        self.env = {
            "HOME": str(self.root),
            "XDG_CONFIG_HOME": str(self.config.parent),
            "XDG_STATE_HOME": str(self.root / "state"),
            "DS_SHELL_NAME": "bash",
            "DS_TEST_LOGS": str(self.root),
        }
        tools = {}
        for name in ("bash", "cat", "dirname"):
            binary = shutil.which(name)
            assert binary is not None, name
            tools[name] = Path(binary)
        self.env["PATH"] = tool_path(self.bin, tools)
        for name in ("herdr", "ssh", "et", "tmux", "termnav", "autossh"):
            stub = self.bin / name
            stub.write_text(
                "#!/bin/sh\n"
                "name=${0##*/}\n"
                'printf "%s\\n" "$@" > "$DS_TEST_LOGS/$name.args"\n'
                'if [ "$name" = ssh ]; then cat >/dev/null; fi\n'
                'if [ "$name" = herdr ]; then exit "${DS_TEST_HERDR_RC:-0}"; fi\n'
                'if [ "$name" = termnav ]; then\n'
                '  [ -n "${DS_TEST_HERDR_ASSET:-}" ] || exit 1\n'
                '  printf "%s\\n" "$DS_TEST_HERDR_ASSET"\n'
                "fi\n"
            )
            stub.chmod(0o700)

    def ds(self, *args: str, **env: str) -> subprocess.CompletedProcess[str]:
        """Run one fixture invocation with a fixed deadline."""
        return subprocess.run(
            [DS, *args],
            env={**self.env, **env},
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=6,
            check=False,
        )

    def calls(self, name: str) -> list[str]:
        """Return exact argument boundaries for the named test double."""
        trace = self.root / f"{name}.args"
        return trace.read_text().splitlines() if trace.exists() else []

    def pty_ds(self, *args: str, **env: str) -> subprocess.CompletedProcess[str]:
        """Use the shared controlling-PTY fixture to exercise the provider lookup."""
        return subprocess.run(
            [sys.executable, PTY_LOGIN, "--timeout", "5", "", "--", DS, *args],
            env={**self.env, **env},
            capture_output=True,
            text=True,
            timeout=7,
            check=False,
        )

    def test_default_starts_only_the_local_native_client(self) -> None:
        result = self.pty_ds(*ATTACH)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls("herdr"), NATIVE_ARGS)
        for name in ("ssh", "et", "tmux"):
            self.assertEqual(self.calls(name), [], name)
        self.assertFalse((self.root / "state").exists())

    def test_host_profile_and_mux_preference_preserve_named_session(self) -> None:
        (self.config / "connect.conf").write_text("studio.example herdr-remote\n")
        result = self.pty_ds("studio.example:work-next", DOTFILES_MUX="herdr")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.calls("herdr"),
            ["--remote", "studio.example", "--session", "work-next"],
        )

    def test_native_client_exit_status_is_preserved(self) -> None:
        self.assertEqual(self.pty_ds(*ATTACH, DS_TEST_HERDR_RC="42").returncode, 42)
        self.assertEqual(self.calls("ssh"), [])

    def test_local_provider_wraps_the_native_client_on_a_pty(self) -> None:
        provider = self.bin / "provider"
        provider.write_text(
            '#!/bin/sh\nprintf "%s\\n" "$@" > "$DS_TEST_LOGS/provider.args"\nexec "$@"\n'
        )
        provider.chmod(0o700)
        result = self.pty_ds(*ATTACH, DS_TEST_HERDR_ASSET=str(provider), DS_TEST_HERDR_RC="42")
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(self.calls("termnav"), ["asset-path", "lib/termnav/shell/herdr-attach.sh"])
        self.assertEqual(self.calls("provider"), ["herdr", *NATIVE_ARGS])
        self.assertEqual(self.calls("herdr"), NATIVE_ARGS)
        self.assertEqual(self.calls("ssh"), [])

    def test_pty_still_attaches_if_the_provider_asset_is_unavailable(self) -> None:
        result = self.pty_ds(*ATTACH, DS_TEST_HERDR_ASSET="relative-path")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls("herdr"), NATIVE_ARGS)
        self.assertEqual(self.calls("provider"), [])

    def test_missing_local_binary_is_actionable(self) -> None:
        (self.bin / "herdr").unlink()
        result = self.ds(*ATTACH)
        self.assertEqual(result.returncode, 127, result.stderr)
        self.assertIn("local machine", result.stderr)
        self.assertEqual(self.calls("ssh"), [])

    def test_native_attach_rejects_existing_only_and_forwarding_options(self) -> None:
        for extra, diagnostic in (
            (("--target", "work"), "only supports ordinary attach"),
            (("-L", "12222:22"), "uses OpenSSH config for forwards"),
            (("-R", "12222:22"), "uses OpenSSH config for forwards"),
        ):
            with self.subTest(extra=extra):
                result = self.pty_ds(*ATTACH, *extra)
                output = result.stdout + result.stderr
                self.assertEqual(result.returncode, 1, output)
                self.assertIn(diagnostic, output)
                self.assertEqual(self.calls("herdr"), [])
                self.assertEqual(self.calls("ssh"), [])

    def test_native_remote_does_not_silently_switch_a_tmux_request(self) -> None:
        result = self.ds("host.example", "-c", "herdr-remote", "--mux", "tmux")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("only carries Herdr", result.stderr)
        self.assertEqual(self.calls("herdr"), [])
        self.assertEqual(self.calls("ssh"), [])

    def test_native_remote_requires_a_local_terminal_before_any_client_launch(
        self,
    ) -> None:
        result = self.ds(*ATTACH)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("local terminal", result.stderr)
        self.assertEqual(self.calls("herdr"), [])
        self.assertEqual(self.calls("ssh"), [])

    def test_host_profile_uses_ssh_and_herdr_for_management(self) -> None:
        (self.config / "connect.conf").write_text("studio.example herdr-remote\n")
        result = self.ds("-l", "studio.example", DOTFILES_MUX="herdr")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls("herdr"), [])
        self.assertEqual(self.calls("ssh")[:3], ["-T", "--", "studio.example"])
        # This method can only open Herdr, so its management means Herdr too.
        self.assertIn(r"--mux\ herdr\ -l", self.calls("ssh")[-1])

    def test_a_herdr_pane_cannot_start_a_second_local_client(self) -> None:
        result = self.pty_ds(*ATTACH, HERDR_ENV="1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("detach from Herdr before using herdr-remote", result.stdout + result.stderr)
        self.assertEqual(self.calls("herdr"), [])

    def test_explicit_herdr_management_uses_remote_ds_over_ssh(self) -> None:
        for args, expected in (
            (("-k", "host.example:work"), r"--mux\ herdr\ -k\ :work"),
            (
                ("--target", "work", "--no-attach", "host.example"),
                r"--mux\ herdr\ --target\ work\ --no-attach",
            ),
        ):
            with self.subTest(args=args):
                result = self.ds("--mux", "herdr", "-c", "herdr-remote", *args)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.calls("herdr"), [])
                self.assertEqual(self.calls("ssh")[:3], ["-t", "--", "host.example"])
                self.assertIn(expected, self.calls("ssh")[-1])

    def test_existing_et_forward_uses_version_independent_long_flags(self) -> None:
        result = self.ds(
            "--mux",
            "herdr",
            "host.example",
            "-c",
            "et",
            "-L",
            "12222:22",
            "-L",
            "18080:8080",
            "-R",
            "9000:9001",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.calls("et"),
            [
                "--tunnel",
                "12222:22,18080:8080",
                "--reversetunnel",
                "9000:9001",
                "host.example",
            ],
        )
        self.assertEqual(self.calls("herdr"), [])


if __name__ == "__main__":
    run_tests()
