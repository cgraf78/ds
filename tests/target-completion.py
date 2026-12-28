"""Exercise the emitted completion in fresh Bash and Zsh terminals."""

from __future__ import annotations

import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Sequence
from pathlib import Path

import clean_env  # noqa: F401
from fixture_processes import FixtureCase, run_tests

TESTS = Path(__file__).resolve().parent
SESSIONS = [
    "alpha-native",
    "ambiguous space",
    "managed-name",
    "legacy-name",
    "space name",
    "colon:target",
    "equal=name",
    "@host-shaped",
    "--option-shaped",
    "init",
    "resurrect",
    "glob*[x]",
    "quotes'double\"",
    "back\\slash",
    "command$(printf BAD)",
    "backtick`printf BAD`",
    "variable$DS_COMPLETION_SENTINEL",
    "bang!history",
    "=leading-equals",
    "~tilde",
    "forest 🌲",
]

MOCK_PROGRAM = """\
import json
import sys
from pathlib import Path

program = Path(sys.argv[0]).name
root = Path(__file__).parent
args = sys.argv[1:]
if program == "ds":
    with (root / "argv.jsonl").open("a") as log:
        print(json.dumps(args), file=log)
elif program == "herdr" and args == ["session", "list", "--json"]:
    print(json.dumps({"sessions": [
        {"name": "redriver", "running": True},
        {"name": "work.v2", "running": True},
        {"name": "-helper", "running": True},
        {"name": "stopped-one", "running": False},
    ]}))
else:
    if args == ["-u", "list-sessions", "-F", "#{session_name}"]:
        print(*(json.loads((root / "sessions.json").read_text())), sep="\\n")
    elif args == ["-u", "list-sessions", "-F", "#{session_name}\\t#{@ds_managed}"]:
        print("alpha-native\\t", "managed-name\\t1", "legacy-name\\t", sep="\\n")
    elif args == ["show-environment", "-t", "=legacy-name", "DS_MANAGED"]:
        print("DS_MANAGED=1")
    else:
        sys.exit(1)
"""


class CompletionTest(FixtureCase):
    """Tab must produce a literal argv value in the shell that runs `ds`."""

    def complete(
        self, shell: str, commands: list[str], sessions: Sequence[str] = SESSIONS
    ) -> list[list[str]]:
        """Run actual Tab inputs against `ds init`, mocking tmux and recording ds argv."""
        executable = shutil.which(shell)
        if executable is None:
            self.skipTest(f"{shell} is not installed")
        bash = shutil.which("bash")
        if bash is None:
            self.skipTest("bash is needed to emit ds init")
        with tempfile.TemporaryDirectory(prefix="ds-target-completion-") as temporary:
            root = Path(temporary)
            tool_dirs = [temporary, str(Path(sys.executable).parent), os.defpath]
            jq = shutil.which("jq")
            if jq:
                tool_dirs.append(str(Path(jq).parent))
            env = {
                "PATH": os.pathsep.join(tool_dirs),
                "HOME": temporary,
                "TMUX_TMPDIR": "/dev/null",
                "XDG_CONFIG_HOME": str(root / "config"),
                "XDG_STATE_HOME": str(root / "state"),
                "XDG_CACHE_HOME": str(root / "cache"),
                "XDG_DATA_HOME": str(root / "data"),
                "HISTFILE": str(root / "history"),
                "INPUTRC": os.devnull,
                "ZDOTDIR": temporary,
                "TERM": "xterm",
                "PS1": "completion-test$ ",
                "DS_COMPLETION_SENTINEL": "WRONG",
            }
            (root / "sessions.json").write_text(json.dumps(sessions))
            config = root / "config" / "ds"
            config.mkdir(parents=True)
            # Leftovers of removed profiles must not be offered as names.
            (config / "profile.conf").write_text("dataprofile window echo\n")
            (config / "profile-scriptprofile.sh").touch()
            (config / "connect.conf").write_text(
                "hostsample ssh hostname.example\n"
                "wildcard* ssh wildcard.example\n"
                "tester@lab.example ssh\n"
                "bad+host ssh\n"
            )
            for name in ("tmux", "herdr", "ds"):
                program = root / name
                program.write_text("#!/usr/bin/env python3\n" + MOCK_PROGRAM)
                program.chmod(0o755)
            snippet = root / "init"
            with snippet.open("w") as output:
                subprocess.run(
                    [bash, str(TESTS.parent / "bin" / "ds"), "init", shell],
                    env=env,
                    cwd=root,
                    stdout=output,
                    timeout=6,
                    check=True,
                )
            setup = f"source {shlex.quote(str(snippet))}"
            if shell == "bash":
                shell_args = ["--noprofile", "--norc", "-i"]
            else:
                shell_args = ["-f", "-i"]
                # Some runners add an insecure site-functions directory.
                # Keep the audit active, but don't let it consume queued Tab
                # test input. The deliberately insecure directory is private
                # to this fixture through its mode-0700 parent.
                optional = root / "optional-completions"
                optional.mkdir()
                optional.chmod(0o777)
                setup = (
                    f"fpath+=({shlex.quote(str(optional))}); "
                    "autoload -Uz compinit && compinit -D -i && " + setup + " || exit 1"
                )
            scripted_input = "\n".join([setup, *commands, "exit 0", ""])
            terminal = subprocess.run(
                [
                    sys.executable,
                    str(TESTS / "pty-login.py"),
                    "--timeout",
                    "5",
                    scripted_input,
                    "--",
                    executable,
                    *shell_args,
                ],
                env=env,
                cwd=root,
                capture_output=True,
                encoding="utf-8",
                errors="replace",
                timeout=10,
                check=False,
            )
            self.assertEqual(terminal.returncode, 0, terminal.stdout + terminal.stderr)
            log = root / "argv.jsonl"
            self.assertTrue(log.exists(), terminal.stdout)
            return [json.loads(line) for line in log.read_text().splitlines()]

    def test_local_targets_use_colon_and_parser_safe_names(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds :alpha\t",
                            "ds :ambiguous\t",
                            "ds -k :alpha\t",
                            "ds -k :ambiguous\t",
                            "ds :ini\t",
                        ],
                    ),
                    [
                        [":alpha-native"],
                        [":ambiguous"],
                        ["-k", ":alpha-native"],
                        ["-k", ":ambiguous"],
                        [":init"],
                    ],
                )

    def test_colon_at_cursor_is_preserved(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(shell, ["ds -k :\t"], ["alpha-native"]),
                    [["-k", ":alpha-native"]],
                )

    def test_target_option_for_attach_and_kill(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds --tar\t",
                            "ds -k --tar\t",
                            "ds --share --tar\t",
                            "ds --share --target alpha\t",
                        ],
                    ),
                    [
                        ["--target"],
                        ["-k", "--target"],
                        ["--share", "--tar"],
                        ["--share", "--target", "alpha"],
                    ],
                )

    def test_kill_host_completion_leaves_room_for_the_required_session(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds -k hostsam\twork",
                            "ds -k --target 'work space' hostsam\t-c ssh",
                        ],
                    ),
                    [
                        ["-k", "hostsample:work"],
                        ["-k", "--target", "work space", "hostsample", "-c", "ssh"],
                    ],
                )

    def test_hosts_need_no_colon_and_profile_files_are_ignored(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds :datapro\t",
                            "ds :scriptpro\t",
                            "ds datapro\t",
                            "ds hostsam\t",
                            "ds @hostsam\t",
                            "ds wildcard\t",
                            "ds tester@lab\t",
                            "ds -l hostsam\t",
                            "ds --killall hostsam\t",
                        ],
                    ),
                    [
                        [":datapro"],
                        [":scriptpro"],
                        ["datapro"],
                        ["hostsample"],
                        ["@hostsam"],
                        ["wildcard"],
                        ["tester@lab.example"],
                        ["-l", "hostsample"],
                        ["--killall", "hostsample"],
                    ],
                )

    def test_mux_completes_values_without_using_tmux_session_names_for_herdr(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds --mu\t",
                            "ds --mux her\t",
                            "ds --mux tm\t",
                            "ds --mux hc\t",
                            "ds --mux hc :alpha\t",
                            "ds --mux herdr :alpha\t",
                            "ds --mux herdr :datapro\t",
                            "ds --mux herdr hostsam\t",
                            "ds --mux tmux --target spac\t",
                        ],
                    ),
                    [
                        ["--mux"],
                        ["--mux", "herdr"],
                        ["--mux", "tmux"],
                        ["--mux", "hc"],
                        ["--mux", "hc", ":alpha"],
                        ["--mux", "herdr", ":alpha"],
                        ["--mux", "herdr", ":datapro"],
                        ["--mux", "herdr", "hostsample"],
                        ["--mux", "tmux", "--target", "space name"],
                    ],
                )

    def test_herdr_names_and_options_follow_the_selected_backend(self) -> None:
        if shutil.which("jq") is None:
            self.skipTest("Herdr inventory requires jq")
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds --mux herdr :red\t",
                            "ds --mux herdr --li\t",
                            "ds --mux herdr -k :red\t",
                            "ds --mux herdr --target work\t",
                            "ds --mux herdr --target -he\t",
                            "ds --mux herdr :stop\t",
                            "ds --mux herdr remote:red\t",
                            "export DOTFILES_MUX=herdr",
                            "ds hostsample --no-a\t",
                            "ds :red\t",
                            "ds --mux tmux :alpha\t",
                        ],
                    ),
                    [
                        ["--mux", "herdr", ":redriver"],
                        ["--mux", "herdr", "--list"],
                        ["--mux", "herdr", "-k", ":redriver"],
                        ["--mux", "herdr", "--target", "work.v2"],
                        ["--mux", "herdr", "--target", "-helper"],
                        ["--mux", "herdr", ":stop"],
                        ["--mux", "herdr", "remote:red"],
                        # The host applies its own default, so tmux stays on offer.
                        ["hostsample", "--no-attach"],
                        [":redriver"],
                        ["--mux", "tmux", ":alpha-native"],
                    ],
                )

    def test_explicit_remote_host_does_not_offer_local_sessions(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds remote:alpha\t",
                            "ds remote -k :alpha\t",
                            "ds 'remote' --target spac\t",
                            "ds remote --target spac\t",
                            "ds remote --tar\t",
                            "ds remote: --tar\t",
                            "ds remote:alpha --tar\t",
                        ],
                    ),
                    [
                        ["remote:alpha"],
                        ["remote", "-k", ":alpha"],
                        ["remote", "--target", "spac"],
                        ["remote", "--target", "spac"],
                        ["remote", "--target"],
                        ["remote:", "--target"],
                        ["remote:alpha", "--tar"],
                    ],
                )

    def test_transport_options_and_literal_values_are_not_hosts(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds -c value --target spac\t",
                            "ds '--target' spac\t",
                            "ds --target @host\t",
                            "ds --target --list hostsam\t",
                            "ds --target init hostsam\t",
                        ],
                    ),
                    [
                        ["-c", "value", "--target", "spac"],
                        ["--target", "space name"],
                        ["--target", "@host-shaped"],
                        ["--target", "--list", "hostsample"],
                        ["--target", "init", "hostsample"],
                    ],
                )

    def test_actions_do_not_suggest_incompatible_target_forms(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds -l :alpha\t",
                            "ds --share hostsam\t",
                            "ds :alpha-native hostsam\t",
                            "ds --connect hostsam\t",
                        ],
                    ),
                    [
                        ["-l", ":alpha"],
                        ["--share", "hostsam"],
                        [":alpha-native", "hostsam"],
                        ["--connect", "hostsam"],
                    ],
                )

    def test_bash_leaves_a_partially_edited_literal_target_unchanged(self) -> None:
        # Ctrl-B moves left without changing the text after the cursor.
        self.assertEqual(
            self.complete(
                "bash",
                [
                    "ds -k --target alpha\x02\t",
                    'ds -k --target "space n"' + "\x02" * 3 + "\t",
                    "ds --target café -k" + "\x02" * 3 + "\t",
                ],
                ["alpha-native", "space name", "caféteria"],
            ),
            [
                ["-k", "--target", "alpha"],
                ["-k", "--target", "space n"],
                ["--target", "caféteria", "-k"],
            ],
        )

    def test_share_still_offers_only_managed_safe_names(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        ["ds --share :mana\t", "ds --unshare :lega\t", "ds --share :alpha\t"],
                    ),
                    [
                        ["--share", ":managed-name"],
                        ["--unshare", ":legacy-name"],
                        ["--share", ":alpha"],
                    ],
                )

    def test_target_preserves_opaque_names(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                commands = [
                    "ds --target spac\t",
                    "ds --target colon\t",
                    "ds --target equal\t",
                    "ds --target @host\t",
                    "ds -k --target --opt\t",
                    "ds --target ini\t",
                    "ds --target resurre\t",
                    "ds --target glob\t",
                    "ds --target quotes\t",
                    "ds --target back\\\\s\t",
                    "ds --target comm\t",
                    "ds --target backtick\t",
                    "ds --target variable\t",
                    "ds --target ban\t",
                    "ds --target \\=lea\t",
                    "ds --target \\~til\t",
                    "ds --target forest\t",
                ]
                self.assertEqual(
                    self.complete(shell, commands),
                    [
                        ["--target", "space name"],
                        ["--target", "colon:target"],
                        ["--target", "equal=name"],
                        ["--target", "@host-shaped"],
                        ["-k", "--target", "--option-shaped"],
                        ["--target", "init"],
                        ["--target", "resurrect"],
                        ["--target", "glob*[x]"],
                        ["--target", "quotes'double\""],
                        ["--target", "back\\slash"],
                        ["--target", "command$(printf BAD)"],
                        ["--target", "backtick`printf BAD`"],
                        ["--target", "variable$DS_COMPLETION_SENTINEL"],
                        ["--target", "bang!history"],
                        ["--target", "=leading-equals"],
                        ["--target", "~tilde"],
                        ["--target", "forest 🌲"],
                    ],
                )

    def test_partial_kill_host_preserves_the_open_quote(self) -> None:
        for shell in ("bash", "zsh"):
            for quote in ("'", '"'):
                with self.subTest(shell=shell, quote=quote):
                    # Readline cannot insert the partial host without closing
                    # the quote, so Bash leaves this word for manual entry.
                    rest = "ple:work" if shell == "bash" else "work"
                    self.assertEqual(
                        self.complete(shell, [f"ds -k {quote}hostsam\t{rest}{quote}"]),
                        [["-k", "hostsample:work"]],
                    )

    def test_completion_avoids_hosts_and_flags_the_parser_rejects(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds bad+\t",
                            "ds -c ssh :alp\t",
                            "ds -L 8000:8000 :alp\t",
                            "ds --target alpha --shar\t",
                            "ds :alpha --conn\t",
                            "ds --list hostsam\t--kil\t",
                        ],
                    ),
                    [
                        ["bad+"],
                        ["-c", "ssh", ":alp"],
                        ["-L", "8000:8000", ":alp"],
                        ["--target", "alpha", "--shar"],
                        [":alpha", "--conn"],
                        ["--list", "hostsample", "--kil"],
                    ],
                )

    def test_editing_a_target_does_not_use_an_inventory_before_later_scope_flags(self) -> None:
        def tab_before_suffix(prefix: str, suffix: str) -> str:
            return prefix + suffix + "\x02" * len(suffix) + "\t"

        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            tab_before_suffix("ds -k --target red", " otherhost"),
                            tab_before_suffix("ds -k --target red", " --mux herdr"),
                            tab_before_suffix("ds -k :red", " --mux herdr"),
                            tab_before_suffix("ds --target red", " -k"),
                        ],
                        ["red-tmux"],
                    ),
                    [
                        ["-k", "--target", "red", "otherhost"],
                        ["-k", "--target", "red", "--mux", "herdr"],
                        ["-k", ":red", "--mux", "herdr"],
                        ["--target", "red-tmux", "-k"],
                    ],
                )

    def test_hook_names_complete_with_an_unqualified_prefix(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds ini\tbash",
                            "ds resu\t",
                            "ds agent\tstat\t",
                            "ds agent-link path xy\t",
                        ],
                    ),
                    [
                        ["init", "bash"],
                        ["resu"],
                        ["agent-link", "status"],
                        ["agent-link", "path", "xy"],
                    ],
                )

    def test_dynamic_mux_does_not_guess_a_session_inventory(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "export CHOSEN_MUX=herdr",
                            'ds -k --mux "$CHOSEN_MUX" --target red\t',
                            'ds -k --mux "$CHOSEN_MUX" :red\t',
                        ],
                        ["red-tmux"],
                    ),
                    [
                        ["-k", "--mux", "herdr", "--target", "red"],
                        ["-k", "--mux", "herdr", ":red"],
                    ],
                )

    def test_empty_prefix_quotes_shell_expansion_characters(self) -> None:
        for shell in ("bash", "zsh"):
            for name in ("=leading-equals", "~tilde", " with surrounding space "):
                with self.subTest(shell=shell, name=name):
                    self.assertEqual(
                        self.complete(shell, ["ds --target \t"], [name]),
                        [["--target", name]],
                    )

    def test_target_completes_after_word_breaks_or_open_quote(self) -> None:
        for shell in ("bash", "zsh"):
            with self.subTest(shell=shell):
                self.assertEqual(
                    self.complete(
                        shell,
                        [
                            "ds --target colon:ta\t",
                            "ds --target equal=na\t",
                            "ds --target space\\ n\t",
                            "ds --target 'space n\t",
                            "ds --target 'quotes\t",
                            'ds --target "comm\t',
                            'ds --target "ban\t',
                        ],
                    ),
                    [
                        ["--target", "colon:target"],
                        ["--target", "equal=name"],
                        ["--target", "space name"],
                        ["--target", "space name"],
                        ["--target", "quotes'double\""],
                        ["--target", "command$(printf BAD)"],
                        ["--target", "bang!history"],
                    ],
                )


if __name__ == "__main__":
    run_tests()
