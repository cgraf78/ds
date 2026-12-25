# Tests

Run `bash tests/ds-ci` for the full local suite or `bash tests/ds-test` for
the CLI and plugin tests. The CI matrix uses the same runner, with ShellCheck
delegated to the inventory job.

## CLI and plugin suites

`tests/ds-test` sources `tests/ds/setup.sh` once, then runs these suites in
one Bash process. Use the runner so the temporary home, mocks, assertion
counts and cleanup traps stay together. Each file is linted separately.

| File under `tests/ds/` | Coverage |
| --- | --- |
| `cleanup.sh` | Test harness cleanup, process identity and temporary files |
| `config.sh` | Discovery, host lookup, examples and target resolution |
| `share.sh` | Upterm sharing, host keys, locks and expiry |
| `snapshots.sh` | Trust snapshots and process lifecycle, sourced by `share.sh` with its OpenSSH fixture |
| `sessions.sh` | Session creation, attachment, restore, list and kill |
| `cli-remote.sh` | CLI parsing, shell integration, interactive logins, Herdr and transports |
| `install-ci.sh` | Installer contracts, workflow text and the shared Actions lock |
| `robustness.sh` | Input edge cases, private tmux, performance and restore behavior |

## Other suites

`tests/install-test` runs the direct-checkout and piped managed-checkout
installer paths on every supported CI runtime, including Termux.

`tests/agent-link-test` covers `ds agent-link` with real `ssh-agent`
processes, a socket that accepts and never answers, the emitted `ds init`
block under Bash and Zsh, and (when tmux and Python exist) the installed
hooks on a private tmux server with two attached clients.
`tests/agent-link-e2e.py` runs the same rules end to end: a private loopback
`sshd` forwards real agents into logins that run `ds init` auto-attach on a
private tmux server, then ET (`etserver` with a private FIFO) and Herdr cases
when those tools are installed. It skips when `sshd` is missing (some CI
images); macOS and images that ship `sshd` run it.

`python3 tests/fixture-cleanup.py` interrupts those private logins with HUP,
INT and TERM and exercises a final session creation during shutdown. The
runner owns a foreground tmux server. Its clients cannot start a replacement.
Run the Python suites as separate processes so the Linux child reaper owns
only the current suite's descendants.

`python3 tests/fixture-tools.py` checks that a wrapper script can load a
sibling helper without finding itself again on the private PATH. It also
checks that a client exiting before the ET command runs reports its status
and terminal output, even when the exit status is zero.

`tests/mux-choice.py` runs every way in, with and without `--mux`, against two
scratch machines with their own defaults, and replays commands that older
versions left in running `autossh` links.

`tests/native-targets.py` exercises literal targeting and lifecycle races on
private tmux sockets. `tests/target-completion.py` sends real Tab keystrokes
through Bash and Zsh and checks the resulting arguments. The Python tests use
temporary homes and only run when their runtime dependencies are available.

Installer coverage verifies the persistent-checkout contract: exact command
and manpage link targets, idempotent retargeting, custom `BIN_DIR`/`MAN_DIR`,
complete source and destination preflight, and checkout-owned bundled plugins.

Use `tests/test-helpers.sh` for the common test harness and `tests/ds/setup.sh`
for shared CLI fixtures. Keep tests deterministic by
using temporary homes, explicit config files, and fake helper commands instead
of depending on the developer's active tmux or SSH environment.
