"""Exercise ds against disposable tmux servers, including command-boundary races."""

import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

import clean_env  # noqa: F401
from fixture_processes import FixtureCase, discard, run, run_tests, stop_tmux

DS = pathlib.Path(__file__).resolve().parents[1] / "bin" / "ds"
TMUX = shutil.which("tmux")


@unittest.skipUnless(TMUX, "tmux is unavailable")
class NativeTargets(FixtureCase):
    def setUp(self):
        self.root = root = pathlib.Path(tempfile.mkdtemp(prefix="ds-native-", dir="/tmp"))
        self.addCleanup(discard, root)
        for folder in ("home", "config", "state", "runtime", "data", "cache", "bin", "plugins"):
            (root / folder).mkdir()
        self.socket = root / "sock"
        self.env = {
            "PATH": f"{root / 'bin'}:{os.environ['PATH']}",
            "HOME": str(root / "home"),
            "XDG_CONFIG_HOME": str(root / "config"),
            "XDG_STATE_HOME": str(root / "state"),
            "XDG_RUNTIME_DIR": str(root / "runtime"),
            "XDG_DATA_HOME": str(root / "data"),
            "XDG_CACHE_HOME": str(root / "cache"),
            "DS_LIB_DIR": str(root / "plugins"),
            "DS_SHELL_NAME": "bash",
            "SHELL": shutil.which("bash"),
            "TERM": "xterm",
            "LANG": "C",
            "TMUX_TMPDIR": "/dev/null",
            "PROBE_TMUX": TMUX,
            "PROBE_SOCKET": str(self.socket),
        }
        self.addCleanup(stop_tmux, TMUX, self.socket)
        shim = root / "bin" / "tmux"
        shim.write_text(
            """#!/bin/sh
unset PROBE_LOG # The shells in the sessions start programs of their own.
real_tmux() { "$PROBE_TMUX" -S "$PROBE_SOCKET" -f /dev/null "$@"; }
if [ "${PROBE_RACE:-}" = create ] && [ "$1" = new-session ]; then
  real_tmux new-session -d -s "$4" -n native 'exec cat' || exit
fi
if [ "${PROBE_RACE:-}" = restart ] || [ "${PROBE_RACE:-}" = setup-restart ]; then
  case "$PROBE_RACE: $* " in
    restart:*'kill-session -t '*|setup-restart:*'set-environment '*)
      old=$(real_tmux display-message -p '#{pid}') || exit
      real_tmux kill-server || exit
      # It still answers for a moment, and would take the new session with it.
      tries=0
      while [ "$((tries += 1))" -lt 100 ]; do
        case $(ps -o stat= -p "$old") in '' | Z*) break ;; esac
        sleep 0.02
      done
      real_tmux new-session -d -s replacement 'exec cat' || exit
      ;;
  esac
fi
real_tmux "$@"
"""
        )
        shim.chmod(0o700)
        self.stub("ssh", "exit 94 # Remote calls must install a test double first.")

    def test_address_defaults_and_local_name(self):
        """Bare ds is local, while a bare positional address is a remote host."""
        self.ds("--no-attach")
        self.ds(":local-name", "--no-attach")
        self.assertEqual(self.sessions(), ["ds", "local-name"])
        self.stub("ssh", 'printf "%s\\n" "$@"')
        result = self.ds("fixture", "--no-attach")
        args = result.stdout.splitlines()
        self.assertEqual(args[:3], ["-t", "--", "fixture"])
        self.assertIn(":ds", args[3])
        self.assertEqual(self.sessions(), ["ds", "local-name"])

    def test_address_splits_named_remote_and_user_ipv6(self):
        self.stub("ssh", 'printf "%s\\n" "$@"')
        for address, host in (
            ("host.example:work", "host.example"),
            ("dev@[2001:db8::1]:work", "dev@2001:db8::1"),
        ):
            with self.subTest(address=address):
                args = self.ds(address, "--no-attach").stdout.splitlines()
                self.assertEqual(args[:3], ["-t", "--", host])
                self.assertIn(":work", args[3])

    def test_remote_kill_does_not_default_to_ds(self):
        for address in ("fixture", "fixture:"):
            with self.subTest(address=address):
                result = self.ds("-k", address, check=False)
                self.assertEqual(result.returncode, 1)
                self.assertIn("session name required for remote", result.stderr)

    def test_remote_management_sends_a_local_address_only_when_named(self):
        self.stub("ssh", 'printf "%s\\n" "$@"')
        for args, operation in ((("-l", "fixture"), "-l"), (("-k", "fixture:work"), r"-k\ :work")):
            with self.subTest(args=args):
                argv = self.ds(*args).stdout.splitlines()
                # A list runs without a terminal, which would mix in the notes.
                self.assertEqual(argv[:3], ["-T" if "-l" in args else "-t", "--", "fixture"])
                self.assertIn(operation, argv[3])
                self.assertNotIn("fixture", argv[3])

    def test_invalid_address_cannot_reach_transport(self):
        for address in ("@fixture", ":", "2001:db8::1", ":bad:name", "bad host"):
            with self.subTest(address=address):
                self.assertEqual(self.ds(address, check=False).returncode, 1)

    def test_duplicate_address_cannot_reach_transport(self):
        result = self.ds("fixture", ":local", check=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("only one address", result.stderr)

    def test_conflicting_actions_fail_without_dispatch(self):
        self.stub("ssh", 'printf "%s\\n" "$@"')
        for args in (
            ("init", "bash", "fixture", "--killall"),
            ("--list", "--killall", "fixture"),
            ("--share", "--unshare", ":work"),
        ):
            with self.subTest(args=args):
                result = self.ds(*args, check=False)
                self.assertEqual(result.returncode, 1)
                self.assertIn("cannot combine", result.stderr)
                self.assertEqual(result.stdout, "")

    def test_hook_names_can_be_named_as_hosts(self):
        self.stub("ssh", 'printf "%s\\n" "$@"')
        for host in ("init", "resurrect"):
            with self.subTest(host=host):
                args = self.ds("-l", host).stdout.splitlines()
                self.assertEqual(args[:3], ["-T", "--", host])
                args = self.ds(f"{host}:", "--no-attach").stdout.splitlines()
                self.assertEqual(args[:3], ["-t", "--", host])
                self.assertIn(":ds", args[3])

    def test_pre_upgrade_upterm_watcher_can_still_expire_its_share(self):
        """A watcher already in memory calls the current installed ds binary."""
        plugin = pathlib.Path(self.env["DS_LIB_DIR"]) / "share-upterm.sh"
        plugin.write_text(
            "_share_load_config() { :; }\n_share_stop() { printf 'stopped %s\\n' \"$1\"; }\n"
        )
        args = ("--unshare", "work", "--share-via", "upterm")
        token = "1" * 32
        for expected, expiry in (("", ""), (token, "2" * 32), ("invalid", "invalid")):
            with self.subTest(expected=expected, expiry=expiry):
                result = self.ds(
                    *args,
                    check=False,
                    DS_UPTERM_EXPECTED_TOKEN=expected,
                    DS_UPTERM_TTL_EXPIRY_TOKEN=expiry,
                )
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
        result = self.ds(*args, DS_UPTERM_EXPECTED_TOKEN=token, DS_UPTERM_TTL_EXPIRY_TOKEN=token)
        self.assertEqual(result.stdout, "stopped work\n")

    def test_upterm_watcher_name_is_opaque_even_when_it_looks_like_an_option(self):
        plugin = pathlib.Path(self.env["DS_LIB_DIR"]) / "share-upterm.sh"
        plugin.write_text(
            "_share_load_config() { :; }\n_share_stop() { printf 'stopped %s\\n' \"$1\"; }\n"
        )
        token = "1" * 32
        for name in ("work space", "--killall"):
            with self.subTest(name=name):
                result = self.ds(
                    "--unshare",
                    name,
                    "--share-via",
                    "upterm",
                    DS_UPTERM_EXPECTED_TOKEN=token,
                    DS_UPTERM_TTL_EXPIRY_TOKEN=token,
                    DOTFILES_MUX="herdr",
                )
                self.assertEqual(result.stdout, f"stopped {name}\n")

    def run_command(self, args, check=True, **env):
        result = run(args, env={**self.env, **env}, encoding="utf-8", timeout=12)
        if check:
            self.assertEqual(result.returncode, 0, (args, result.stdout, result.stderr))
        return result

    def tmux(self, *args, check=True):
        """Never send a fixture command to the user's default server."""
        return self.run_command([TMUX, "-u", "-S", self.socket, "-f", "/dev/null", *args], check)

    def ds(self, *args, check=True, **env):
        return self.run_command([DS, *args], check, **env)

    def create(self, name):
        return self.tmux(
            "new-session", "-d", "-P", "-F", "#{session_id}", "-s", name, "exec cat"
        ).stdout.strip()

    def sessions(self):
        return self.tmux("list-sessions", "-F", "#{session_name}", check=False).stdout.splitlines()

    def stub(self, name, script):
        command = self.root / "bin" / name
        command.write_text(f"#!/bin/sh\n{script}\n")
        command.chmod(0o700)

    def test_list_includes_native_and_managed_under_c_locale(self):
        self.create("  résumé  ")
        self.ds(":made-by-ds", "--no-attach")
        self.assertIn("  résumé  : 1 windows", self.ds("-l").stdout)
        self.assertIn("made-by-ds: 1 windows", self.ds("-l").stdout)

    def test_shared_annotation_follows_identity_after_rename(self):
        target = self.create("original")
        identity = self.tmux(
            "display-message", "-p", "-t", target, "#{pid}:#{start_time}:#{session_id}"
        ).stdout.strip()
        self.tmux("rename-session", "-t", target, "renamed")
        self.create("original")
        plugin = pathlib.Path(self.env["DS_LIB_DIR"]) / "share-fixture.sh"
        plugin.write_text(
            """_share_running() { return 0; }
_share_current_session() { printf '%s\n' original; }
_share_current_record() { printf '%s\toriginal\n' "$PROBE_SHARE_IDENTITY"; }
"""
        )
        result = self.ds("-l", PROBE_SHARE_IDENTITY=identity)
        self.assertEqual(
            result.stdout.splitlines(),
            ["original: 1 windows (detached)", "renamed: 1 windows (detached) [shared]"],
        )

    def test_remote_et_keeps_a_literal_name_in_one_argument(self):
        plugins = pathlib.Path(self.env["DS_LIB_DIR"])
        shutil.copyfile(DS.parents[1] / "lib/plugins/connect-et.sh", plugins / "connect-et.sh")
        argv = self.root / "handoff"
        self.stub("ssh", 'cat > "$PROBE_HANDOFF"')
        self.stub("et", 'printf "%s\\n" "$@"')
        result = self.ds("--target", "@work space", "fixture", "-c", "et", PROBE_HANDOFF=str(argv))
        self.assertEqual(argv.read_text().splitlines(), ["--target", "@work space"])
        self.assertEqual(result.stdout.strip(), "fixture")

    def test_remote_et_hands_off_an_explicitly_local_address(self):
        plugins = pathlib.Path(self.env["DS_LIB_DIR"])
        shutil.copyfile(DS.parents[1] / "lib/plugins/connect-et.sh", plugins / "connect-et.sh")
        argv = self.root / "handoff"
        self.stub("ssh", 'cat > "$PROBE_HANDOFF"')
        self.stub("et", 'printf "%s\\n" "$@"')
        result = self.ds("fixture:work", "-c", "et", PROBE_HANDOFF=str(argv))
        self.assertEqual(argv.read_text().splitlines(), [":work"])
        self.assertEqual(result.stdout.strip(), "fixture")

    def test_literal_kill_does_not_interpret_name_as_an_id(self):
        self.assertEqual(self.create("ordinary"), "$0")
        self.create("$0")
        self.ds("-k", "--target", "$0")
        self.assertEqual(self.sessions(), ["ordinary"])

    def test_literal_kill_is_case_sensitive_with_inherited_bash_options(self):
        self.create("Case")
        self.create("case")
        self.ds("-k", "--target", "case", BASHOPTS="nocasematch")
        self.assertEqual(self.sessions(), ["Case"])

    def test_literal_target_distinguishes_empty_from_missing(self):
        self.create("")
        self.create("ordinary")
        self.ds("-k", "--target", "")
        self.assertEqual(self.sessions(), ["ordinary"])

    def test_literal_missing_does_not_create_or_fall_back(self):
        self.create("kept")
        result = self.ds("--target", "@missing", "--no-attach", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no session '@missing'", result.stderr)
        self.assertEqual(self.sessions(), ["kept"])

    def test_literal_attach_reaches_the_session_in_a_pty(self):
        target = self.create("-h")
        harness = pathlib.Path(__file__).with_name("pty-login.py")
        # The harness owns the controlling terminal and continuously drains
        # terminal output. In particular, a small PTY buffer cannot block
        # the attach client from processing the detach request on macOS.
        with subprocess.Popen(
            [sys.executable, harness, "--timeout", "12", "", "--", DS, "--target", "-h"],
            env=self.env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        ) as child:
            attached = False
            try:
                deadline = time.monotonic() + 8
                while time.monotonic() < deadline and child.poll() is None:
                    clients = self.tmux("list-clients", "-F", "#{session_id}").stdout.splitlines()
                    if target in clients:
                        attached = True
                        self.tmux("detach-client", "-s", target)
                        break
                    time.sleep(0.025)
            finally:
                if not attached:
                    self.tmux("kill-server", check=False)
                # The harness already owns a bounded wait and reaps ds.
                output, _ = child.communicate()
            self.assertTrue(attached, output)
            self.assertEqual(child.returncode, 0, output)

    def test_native_attach_does_not_install_options_or_hooks(self):
        target = self.create("native")
        self.tmux("set-option", "-g", "pane-border-format", "#H #P")
        self.ds(":native", "--no-attach")
        self.assertEqual(self.tmux("show-options", "-qv", "-t", target, "status-left").stdout, "")
        self.assertEqual(self.tmux("show-options", "-qv", "-t", target, "@ds_managed").stdout, "")
        self.assertNotIn("after-new-window", self.tmux("show-hooks", "-t", target).stdout)

    def test_concurrent_native_creator_keeps_its_session(self):
        self.ds(":race", "--no-attach", PROBE_RACE="create")
        self.assertEqual(
            self.tmux("list-windows", "-t", "race", "-F", "#{window_name}").stdout, "native\n"
        )
        self.assertEqual(self.tmux("show-options", "-qv", "-t", "race", "@ds_managed").stdout, "")

    def test_kill_rejects_recycled_id_on_a_restarted_server(self):
        self.create("original")
        result = self.ds("-k", ":original", PROBE_RACE="restart", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("killed original", result.stdout)
        self.assertEqual(self.sessions(), ["replacement"])

    def test_killall_requires_a_session_local_marker(self):
        self.create("plain")
        self.create("legacy")
        self.ds(":managed", "--no-attach")
        self.tmux("set-environment", "-t", "legacy", "DS_MANAGED", "1")
        self.tmux("set-option", "-g", "@ds_managed", "1")
        self.ds("--killall")
        self.assertEqual(self.sessions(), ["plain"])

    def test_reconciliation_cannot_mark_a_restarted_server(self):
        target = self.create("ordinary")
        self.tmux("set-environment", "-t", target, "DS_MANAGED", "1")
        result = self.ds(
            "--target", "ordinary", "--no-attach", PROBE_RACE="setup-restart", check=False
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.sessions(), ["replacement"])
        self.assertEqual(self.tmux("show-options", "-qv", "-t", target, "@ds_managed").stdout, "")
        self.assertNotEqual(
            self.tmux("show-environment", "-t", target, "DS_MANAGED", check=False).returncode, 0
        )

    def test_a_new_session_that_vanishes_during_setup_is_named(self):
        result = self.ds(":fresh", "--no-attach", PROBE_RACE="setup-restart", check=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("session 'fresh' disappeared during setup", result.stderr)

    def test_a_command_list_stops_at_its_first_failure(self):
        target = self.create("listed")
        script = """. "$1"
        identity=$(_tmux_session_identity "$2") || exit 9
        guard() { _tmux_guard "$identity" "$@" 2>/dev/null; echo "$?"; }
        guard set-option -t "$2" @first ';' "$_DS_TMUX_THEN" set-option -t "$2" @second $'a\\nb; c'
        guard set-option -t "$2" @third 1 "$_DS_TMUX_THEN" set-option -t "$2" no-such-option 1 \\
          "$_DS_TMUX_THEN" set-option -t "$2" @fourth 1
        """
        result = self.run_command(["bash", "-c", script, "bash", DS, target], DS_SOURCED="1")
        self.assertEqual(result.stdout.splitlines(), ["0", "1"])
        options = {
            name: self.tmux("show-options", "-qv", "-t", target, name).stdout
            for name in ("@first", "@second", "@third", "@fourth")
        }
        self.assertEqual(
            options, {"@first": ";\n", "@second": "a\nb; c\n", "@third": "1\n", "@fourth": ""}
        )

    def test_plugins_are_found_next_to_ds(self):
        # A folder of its own, since the plugin tells that it was loaded.
        home = self.root / "home"
        tree = home / "a tree"
        (tree / "bin").mkdir(parents=True)
        (tree / "lib" / "plugins").mkdir(parents=True)
        shutil.copy(DS, tree / "bin" / "ds")
        (tree / "lib" / "plugins" / "share-probe.sh").write_text("echo loaded\n")
        (home / "links").mkdir()
        (home / "links" / "relative").symlink_to("../a tree/bin/ds")
        (home / "links" / "absolute").symlink_to(tree / "bin" / "ds")
        (tree / "bin" / "sibling").symlink_to("ds")
        for folder, command in (
            (home, "a tree/bin/ds"),
            (tree, "bin/ds"),
            (tree / "bin", "./ds"),
            (tree / "bin", "sibling"),
            (home / "links", "./relative"),
            (home, "links/relative"),
            (home, str(home / "links" / "relative")),
            (home, "links/absolute"),
        ):
            with self.subTest(folder=folder.name, command=command):
                # bash finds a bare name in the working folder, as `bash ds` does.
                script = 'cd "$1" && exec bash "$2" --mux tmux -l'
                result = self.run_command(
                    ["bash", "-c", script, "bash", folder, command],
                    DS_LIB_DIR="",
                    CDPATH=".",
                )
                self.assertEqual(result.stdout.splitlines()[0], "loaded")

    def test_a_start_runs_few_programs(self):
        # Each one costs 12 to 18 ms on macOS, in front of every session.
        log = self.root / "programs"
        for name in ("basename", "chmod", "date", "dirname", "hostname", "id", "mkdir", "gnumkdir",
                     "readlink", "rmdir", "stat", "uname"):  # fmt: skip
            if real := shutil.which(name, path=os.environ["PATH"]):
                self.stub(name, f'echo {name} >>"${{PROBE_LOG:-/dev/null}}"\nexec "{real}" "$@"')
        link = self.root / "home" / "ds"
        link.symlink_to(DS)
        bash_5 = self.run_command(["bash", "-c", "echo $((BASH_VERSINFO[0] >= 5))"]).stdout == "1\n"

        def programs(session, command=DS):
            log.write_text("")
            # Without a given folder, ds looks for its plugins next to itself.
            self.run_command([command, "--no-attach", session], DS_LIB_DIR="", PROBE_LOG=str(log))
            names = [name.removeprefix("gnu") for name in log.read_text().split()]
            return {name: names.count(name) for name in sorted(set(names))}

        # Minimal systems have no hostname, and Bash before 5 has no clock.
        once = {"hostname" if shutil.which("hostname") else "uname": 1}
        if not bash_5:
            once["date"] = 1
        # The first one makes the folders of ds, the second finds them.
        self.assertEqual(programs(":first"), {"chmod": 2, **once, "mkdir": 7, "rmdir": 1})
        self.assertEqual(programs(":second"), {"chmod": 2, **once, "mkdir": 5, "rmdir": 1})
        self.assertEqual(programs(":second"), {"chmod": 1})
        self.assertEqual(programs(":second", command=link), {"chmod": 1, "readlink": 1})

    def test_leftover_profile_files_and_dashes_have_no_meaning(self):
        config = pathlib.Path(self.env["XDG_CONFIG_HOME"]) / "ds"
        config.mkdir()
        # ds once ran these files for a session of that name, and for names
        # that begin with it and a dash.
        (config / "profile-old.sh").write_text("echo sourced; _profile_old() { echo called; }\n")
        (config / "profile.conf").write_text("row renamed echo typed\n")
        for name in ("old", "old-work", "row", "row-work", "dev", "chat"):
            with self.subTest(name=name):
                result = self.ds(f":{name}", "--no-attach")
                self.assertEqual((result.stdout, result.stderr), ("", ""))
                windows = self.tmux(
                    "list-panes", "-s", "-t", f"={name}", "-F", "#{window_index} #{window_name}"
                ).stdout.splitlines()
                self.assertEqual(len(windows), 1)
                self.assertNotIn("renamed", windows[0])
                self.assertEqual(
                    self.tmux("show-options", "-qv", "-t", f"={name}:", "@ds_managed").stdout, "1\n"
                )


if __name__ == "__main__":
    run_tests()
