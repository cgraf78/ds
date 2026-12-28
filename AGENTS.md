# AGENTS.md

## About

`ds` is a Bash 4+ CLI that creates and manages tmux dev sessions
locally or on remote hosts. It installs from the git checkout; the
checked-out commit is the installed identity.

## Architecture

Single-file CLI (`bin/ds`) plus plugins. Plugin discovery
(`_find_plugin`, `_glob_plugins`) searches the user config dir
(absolute `XDG_CONFIG_HOME` or `$HOME/.config`, then `ds/`) before
`lib/plugins/`.

- **Connect methods** (`connect-<method>.sh`): `_connect_<method>()`.
  Built-in: `ssh`, `herdr-remote`. Bundled: `autossh`, `et`. Other
  plugins carry remote Herdr only if `_connect_<method>_supports herdr`
  succeeds (`_connect_carries_herdr`, probed in a subshell). Otherwise
  an explicit `--mux herdr` fails in `_remote`.
- **Share backends** (`share-<backend>.sh`): `_share_start`,
  `_share_stop`, `_share_info`, `_share_running`,
  `_share_current_session`, `_share_load_config`. Bundled: `upterm`.

A session name has no further meaning; the default is `ds`. `ds` builds
no layouts, and ignores leftover `profile*` files of earlier versions. A
positional address is a host (`HOST` or `HOST:SESSION`) or an explicitly
local name (`:SESSION`). The peer receives local addresses, not the
caller's remote address. `connect*.conf` maps host globs to methods
(first match wins; default `ssh`). For `ssh` and `autossh`, `_remote`
runs the remote `ds` via a login shell (`_remote_ds_command`); `et`
seeds an `attach-next` file over ssh that the remote `ds init` snippet
consumes. The opt-in `herdr-remote` method runs `herdr --remote` on the
caller and leaves transport policy to OpenSSH.

`_choose_mux` is the only place that picks tmux or Herdr: explicit `--mux`,
then the multiplexer a local command runs in, then `DOTFILES_MUX`, then
tmux. Only the machine that holds the session runs it. `_remote`, the
connect handoff and the login hook pass on an explicit `--mux` and never
set `DOTFILES_MUX` for the peer, except for a peer too old for `--mux`. An
action that the chosen one lacks fails and names the `--mux` that can.
`_refuse_twin`, `_hint_other_mux` and `_note_other_mux` ask the other one,
with a two-second limit, and only without an explicit `--mux`.
`tests/mux-choice.py` holds the table.

State lives under `${XDG_STATE_HOME:-$HOME/.local/state}/ds/` (mode
`0700`); `DS_STATE_DIR` overrides it.

The SSH agent link (`_agent_link_*`, `ds agent-link`) is the only code that
moves `~/.ssh/auth_sock` (or `DS_AGENT_LINK`). Only a new attach moves it:
the local attach paths (`_agent_link_prepare_attach`, never `_remote` or
`herdr --remote`) and the tmux hooks at index 150, installed by
`tmux-hooks --apply` or embedded from `tmux-hooks --print`. Both build from
`_agent_link_tmux_hook_specs`; the hook argv is a stable interface. `ds init`
logins only repair a target that no longer answers, and panes only adopt the
link when their socket is missing or gone. A forwarded agent never displaces
a live local one; the origin is recorded per target in `agent-link.origin`.
Hook and background modes stay silent and exit 0.

## Invariants

- `DS_SOURCED=1` loads `bin/ds` functions without arg parsing (tests).
- Resolve literal names from a UTF-8 tmux inventory, then target the session
  ID on that server instance. A name such as `$0` is not safe even with tmux's
  `=` target prefix.
- Local `@ds_managed` (session option; `DS_MANAGED` env as legacy fallback)
  marks sessions created by ds; an inherited global marker does not authorize
  bulk kill.
- `ds resurrect ...` is retired but stays a reserved word that does nothing and
  exits 0: tmux servers started before its removal call it from their hooks.
- `support/install-checkout.sh` must stay Bash 3.2-safe: it runs under
  macOS system Bash before checking that Bash 4+ is first on `PATH`.
- Running `autossh` links repeat the command they were started with
  (`FROZEN` in `tests/mux-choice.py`), so `DOTFILES_MUX=tmux` with `:ds`
  must keep attaching to the existing tmux session `ds`.
- The parser must keep rejecting `ds @x -h` without printing usage, and
  accepting `--target x -h` and `--mux tmux -h`: `_remote_ds_command`
  probes a peer that way to detect one older than host-first addresses
  (a81d746). Remove that branch once no such peer remains.

## Testing

- Run `bash tests/ds-ci` locally. It runs ShellCheck over the `program`
  rows of `.github/shellcheck-files.txt`, then `tests/install-test`,
  `tests/ds-test`, `tests/agent-link-test` and the available Python tests.
- Run `bash tests/ds-test` for the CLI and plugin suites. The runner sources
  the files in `tests/ds/` in order and reports one total. See
  [the suite map](tests/README.md) before adding cases. Register new suites
  in the runner and as separate `program` rows in the ShellCheck inventory.
- CI: `DS_SKIP_SHELLCHECK=1 bash tests/ds-ci` on the full matrix, on
  every PR and push to `main`. The shared `tmux-pinned` profile supplies
  the executable required by the Linux and macOS runs.
  Follow the [managed tmux update procedure](https://github.com/cgraf78/actions/blob/main/docs/workflow-api.md#updating-the-managed-tmux-build).
- Termux: `bash tests/install-test` plus `timeout 30 bash bin/ds --help`.
- The protected `shell / Required` check in `_shell-required.yml` requires
  both the shared shell matrix and `tests/herdr-paste-e2e.py`. The Ubuntu
  E2E uses Xvfb, a real clipboard and WezTerm, the Termnav paste action,
  and the managed Herdr build over private OpenSSH and ET processes. It
  covers both ET stdio and loopback forwarding after a forced disconnect.
- `tests/ds/config.sh` sources the checked-in `examples/`, so keep them valid.

## Test isolation

- Each `*-test` file loads `tests/lib/clean-env.sh` as its first command. It
  starts the suite once more with listed variables only, a `HOME` below which
  nothing can exist, no live tmux or Herdr server and, on Linux, no way to
  become root. A Python test imports `tests/clean_env.py` for the same. The
  file comes from `test-start/` of cgraf78/actions by `consumer-ci/sync.sh`;
  never edit the copy. A variable that the tests need belongs into
  `tests/lib/clean-env.conf`. CI refuses a changed copy and a suite that does
  not load it first.
- `tests/ds/setup.sh` sets `HOME` to a temporary `TEST_HOME`, unsets
  `XDG_CONFIG_HOME` and `XDG_STATE_HOME`, sources `bin/ds` with
  `DS_SOURCED=1`, and mocks `tmux` and `upterm`. Never depend on a live
  tmux or SSH setup. Keep shared fixtures in this file. Run the suites
  through `tests/ds-test` so they share the cleanup traps and process ledger.
- `tests/ds/robustness.sh` starts a real tmux when tmux is on `PATH`. A
  shim pins it to a server with `-S <tmpdir>/sock -f /dev/null` and `TMUX`
  cleared, and kills that server afterwards. New real-tmux tests must do
  the same. The default server and `-L NAME` cannot start in a test.

## CI and generated files

- CI's ShellCheck job fails on any shell program missing from
  `.github/shellcheck-files.txt` (untracked files included) and on stale
  rows; local `tests/ds-ci` does not detect this. Before pushing, run
  `bash <actions@lock>/.github/actions/shellcheck-inventory/run.sh "$PWD" .github/shellcheck-files.txt`,
  where `<actions@lock>` is a cgraf78/actions checkout at the SHA in
  `.github/cgraf78-actions.lock`.
- `install.sh` is generated by cgraf78/actions checkout-installer and
  byte-checked by `actions-sync`; never edit it. Install logic lives in
  `support/install-checkout.sh`. After editing
  `scripts/checkout-installer.conf`, run `consumer-ci/sync.sh <this checkout>`
  from a cgraf78/actions checkout at the SHA in
  `.github/cgraf78-actions.lock`.
- `.github/cgraf78-actions.lock` and every `uses: cgraf78/actions/...@sha`
  move together, only via `consumer-ci/sync.sh`.
- `tests/ds/install-ci.sh` pins workflow text (`test.yml`, `_shell-required.yml`,
  the `actions-sync` job, `retry-infrastructure.yml`,
  `dependabot-automerge.yml`) and the lock SHA; edit it together with them.
- `retry-infrastructure.yml` keys on the workflow name `Tests`; don't rename it.

## Release

None; installs track `main`.
