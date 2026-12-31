# ds — Dev Session Launcher

[![Tests](https://github.com/cgraf78/ds/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/cgraf78/ds/actions/workflows/test.yml?query=branch%3Amain)
[![License](https://img.shields.io/badge/license-MIT-67ac09)](LICENSE)
[![Bash](https://img.shields.io/badge/bash-%3E%3D4.0-blue)](#install)
[![Platform](https://img.shields.io/badge/platform-Linux%20%7C%20macOS%20%7C%20WSL-lightgrey)](#install)

`ds` creates and attaches dev sessions, here or on another host, with one
command (`ds :dev`, `ds myhost:dev`). It opens tmux, the Herdr TUI or Herdr Core with hc-tui where you
[choose that](#tmux-or-herdr). Ordinary remote use needs `ds` installed on both
ends. Connection methods and share backends are pluggable.

Unlike tmuxinator or tmuxp, `ds` manages sessions, not layouts, and needs no
file per project. Unlike sesh or tmux-sessionizer, which pick among local
sessions and directories, it reaches remote hosts over SSH, autossh, or Eternal
Terminal. It can also auto-attach on SSH login, and can use Upterm to give a
collaborator a login shell on the host, restricted to one GitHub user or an
`authorized_keys` file. With neither restriction set, `ds` asks before sharing
and aborts unless you confirm.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/cgraf78/ds/main/install.sh | bash
```

This keeps a shallow, updateable checkout under
`${XDG_DATA_HOME:-$HOME/.local/share}/cgraf78/checkouts/ds` and publishes links to
its `ds` command and manual page. It does not use a release asset or copy a
second runtime tree. Git and Bash 4+ (available as `bash` on `PATH`) are
required.

To choose and manage the checkout yourself instead:

```bash
git clone https://github.com/cgraf78/ds.git
cd ds
bash install.sh
```

Keep that checkout in place: the installer publishes version-coupled links to
`bin/ds` and the `ds(1)` manual page, while bundled plugins remain owned by the
checkout under `lib/plugins`. Updating the checkout therefore updates the
command and its plugins together without a second installed library tree.
Rerunning the curl command safely fast-forwards its clean managed checkout
before republishing the same links.

The default prefix is `~/.local`. Set `PREFIX` to move both public links, or
set `BIN_DIR` and `MAN_DIR` to choose their destinations independently. The
installer retargets existing symlinks but refuses to replace real files or
directories.

## Usage

```bash
ds                              # default session "ds"
ds :dev                         # session "dev"
ds :dev-work                    # session "dev-work"

ds myhost:dev                   # dev session on remote host
ds myhost                       # default session on remote host
ds myhost -L 3011:3011          # forward local port 3011 → remote 3011 (ssh -L shorthand)
ds myhost -R 3333:2222          # reverse-forward remote port 3333 → local 2222 (ssh -R shorthand)

ds -l                           # list all sessions of the selected multiplexer
ds -l myhost                    # list sessions on remote host

ds --target 'work:notes'         # attach by exact name, never create
ds myhost --target '@notes'      # attach to a literal name on myhost
ds -k :dev                      # kill local session "dev"
ds -k myhost:dev                # kill remote session "dev"
ds -k --target 'work space'      # kill one session by exact name
ds -k                           # kill current session (inside tmux or Herdr)
ds --killall                    # kill all ds sessions

ds --share                      # share current session via upterm
ds --share :dev                 # share session "dev"
ds --unshare                    # stop sharing
ds --share-via upterm           # create/attach and share in one step

ds init bash                    # print Bash shell integration snippet
ds init zsh                     # print Zsh shell integration snippet
```

An unqualified address is a host. An empty host before the colon selects
the local machine. Create-or-attach defaults to session `ds` when the
name is omitted. A remote stop must specify the name, for example
`ds -k myhost:dev`. An SSH user can be written as `user@myhost`. Put IPv6
literals in brackets and quote the address, for example
`ds 'user@[2001:db8::1]:dev'`.

`HOST:` also means a host with no named session. Use it to attach to
a host alias named `init`, `resurrect`, or `agent-link` without invoking that
command. (`resurrect` is a retired tmux hook that does nothing.)
Choose one operation per invocation.

This replaces the old host marker and bare local session syntax. Update
scripts that pass a named local session to use `:SESSION`. An older
client sends an unqualified session name that a newer peer treats as a
hostname, so update a client before it reaches newer peers. A current
client still reaches a peer that predates this syntax (one that cannot
update, such as an offline host) over SSH and autossh: the remote command
asks the peer's own parser and sends it the old bare session name.
`--target` and an explicit `--mux herdr` or `--mux hc` need a peer that supports them
and fail with an update message otherwise. ET attach and plugins that run
the peer `ds` from the trailing arguments still need both ends updated.
Reload the shell integration in open shells after updating.

Listing and single-session operations work with sessions created directly by
tmux as well as sessions created by `ds`. Addresses like `:dev` and
`myhost:dev` use attach-or-create. Use `--target NAME` for
existing-only attach or kill, including names with spaces or names that look
like options, hosts, or tmux IDs. Quote the operand as needed. If a session
has an empty name, type `--target ''`. Attaching to a native session does not
add `ds` status settings.

`--killall` only kills sessions with a session-local `ds` ownership marker
(including legacy managed sessions). Listing and targeting use
one tmux server at a time, normally the current socket inside tmux and the
default socket outside. They do not scan other sockets.

### tmux or Herdr

`ds` uses `--mux` if you give it, otherwise the multiplexer you are inside
(local commands only), otherwise `DOTFILES_MUX` (`tmux`, `herdr` or `hc`) of the
machine that holds the session, or tmux if that is not set. It never switches to
the other one by itself: if it can't do what you asked, it stops and says which
`--mux` can.

So the machine that holds a session decides, not the one you call from:
`ds myhost`, a plain `ssh myhost` with auto-attach and a `ds` typed there all
open the same one. Export `DOTFILES_MUX` there in a file that every login shell
reads, not only interactive ones: `~/.zprofile` or `~/.zshenv` for Zsh, and
`~/.bash_profile` for Bash. `ds myhost` starts the same shell there as the one you
call from, so set it for each shell you use. Values other than `tmux`, `herdr` and `hc`
are an error.

`ds myhost` needs a current `ds` on the calling machine for this. Over SSH and
autossh, an older one asks for tmux, or for Herdr if its own `DOTFILES_MUX` says
so. Over ET it does not pass on an explicit `--mux tmux`.

All three can run at once, so `ds` points to the other ones where that helps:

- Before it creates a session other than `ds`, it checks whether the other
  multiplexer already runs one with that name. If so, it creates nothing and
  tells you to repeat the command with `--mux`.
- `-k` and `--target` give the same hint for a name that only runs there.
- `ds -l` notes on stderr how many sessions the other one runs.

An explicit `--mux` skips these checks. So does an `autossh` link that is already
running: it repeats the command it was started with.

`--killall` and sharing work with tmux only. `--no-attach` for a new session works
with tmux and Herdr Core.
A host that uses the [`herdr-remote`](#optional-local-herdr-client) method counts
as `--mux herdr`, because that method can do nothing else.

### Herdr Core and hc-tui

```bash
ds --mux hc :work                  # start or attach to a named Core using hc-tui
ds --mux hc :work --no-attach      # start the core without a client
ds --mux hc -l                     # active Core sessions
ds --mux hc --target work.v2       # attach to a verified running core
ds --mux hc -k :work               # stop the core and its programs
ds --mux hc myhost:work -c ssh     # hc-tui runs on the session host
ds --mux hc myhost:work -c et      # use the persistent ET transport
ds --mux hc myhost:work -c hc-remote # hc-tui runs on the calling machine
```

Install [Herdr Core](https://github.com/herdrdev/herdr-core), its `hc` command,
`hc-tui`, and Python 3 on the session host for local, SSH, autossh and ET
operations. Both ends of a remote ds connection need a ds version supporting
`--mux hc`. Set `DOTFILES_MUX=hc` on the destination only if you want this to
become its default. Core sessions use native `HC_SESSION` names, with `ds` as
the default. The running session inventory uses Core's state directory and
owned Unix sockets, without automatically starting any stopped cores.
`--target NAME --no-attach` checks an existing core; ordinary
`--no-attach` starts a missing core. Stopping a core ends its programs;
kept terminals remain pending and can acquire new shells when the core starts.
From a verified Core terminal an attach to its own session does nothing.
Detach to open a different local Core session.

After replacing a managed `hc` executable with a newer release, run
`ds --mux hc --restart-older /absolute/path/to/hc` on the session host.
This checks running local named cores, gracefully restarts those running an
older release in the same channel from that executable path, and verifies the
replacement Core identity and version. Live terminal programs remain with
their holders during the handoff. Current or newer releases, other installations,
and stopped sessions are left alone. The command requires verifiable local process evidence
on Linux or macOS, accepts no host or session target, and returns a nonzero
status if a verified handoff fails. It is suitable for an installer that already
owns the executable and release selection.

The supported release channels are official `X.Y.Z`, Followcat
`X.Y.Z-followcat.N` or `X.Y.Z+followcat.N`, and independently published
`X.Y.Z+followcat.N.local`. Followcat revisions are ordered numerically within
each upstream version. A legacy suffix can migrate to build metadata at the
same revision. To intentionally migrate a managed installation between
channels, append `--switch-channel`. The selected release must have the same
or a newer upstream version than the running Core. A switch between the two
fork channels must also retain or advance the revision at the same upstream
version. Equal and older releases in the same channel remain untouched, even
with `--switch-channel`, apart from the legacy-to-metadata migration. A build
with metadata cannot return to the legacy suffix without increasing the
upstream version.

`hc-remote` runs hc-tui directly against a named remote Core over its native SSH
bridge. Install hc-tui on the caller and hc on the destination. This lets the
local client own the clipboard, images and browser actions. It uses the SSH
destination and OpenSSH configuration and accepts ordinary attach requests.
It does not refresh the ds SSH agent link on the remote host, which ordinary
ds SSH and ET attaches do. Forwarding flags and literal existing-only attaches
use SSH or ET instead. A host configured with `hc-remote` selects `hc`
automatically; management continues to use one-shot SSH and remote ds.

### Herdr TUI

```bash
ds --mux herdr                       # native Herdr session named ds
ds --mux herdr :work                  # native Herdr session named work
ds --mux herdr -l                    # running sessions, one native name per line
ds --mux herdr --target work.v2      # attach only, never create or restart
ds --mux herdr -k :work               # stop the server, keeping its saved layout
ds --mux herdr myhost:work -c ssh   # the same name on another host
ds --mux herdr myhost:work -c et    # the same session over Eternal Terminal
```

Install the standalone `herdr` TUI on the host that will run the session.
With ordinary SSH, autossh, or ET, both machines need a `ds` version that
supports `--mux`, but only the session host needs Herdr. `ds` delegates create-or-attach to
Herdr itself, so reconnecting preserves the session's existing workspaces,
tabs, and panes.
Bare `ds` with Herdr selected names the session `ds`, not Herdr's `default`.
On first launch from your home directory, `ds` also labels Herdr's initial
workspace `ds` instead of `~` when Python 3 is available. Existing workspaces
and directory-based labels for projects are unchanged.

An explicit `--mux herdr` reaches another host over SSH, autossh, ET, and any
[connect plugin](#connect-methods) that declares Herdr support. With other
plugins it fails before connecting.
When the host already selects ET, `ds myhost` uses it without `-c et`.
ET uses the same shell-startup handoff as tmux, including the same
requirements for the remote shell described below. The separate
[`herdr-remote` method](#optional-local-herdr-client) is opt-in.

Herdr's listing shows running servers, including those started outside `ds`.
Use `herdr session list` to see stopped layouts too. Install `jq` on the
session host for the inventory and pane-context checks. An untargeted
`ds -k` stops the current session only from a verified Herdr pane. Stopping
ends its live pane processes but does not delete the saved layout. A normal
`ds :NAME` can restart a stopped session. Use `--target NAME --no-attach` to
check whether it is running without opening a client.

Inside a Herdr pane, attaching to the verified current session is a no-op. You
can open Herdr on another host from there; `Ctrl+B Ctrl+B` then reaches the inner
one.
Stock Herdr cannot move an attached client between named sessions from a
pane. Detach, then run `ds :NAME` from the outer shell. For an SSH or ET
connection that exits on detach, reconnect with `ds --mux herdr HOST:NAME`.

`ds init` serves all three backends.

Remote `-l`, `-k`, `--killall`, and `--no-attach` run the peer's `ds` directly
over SSH by default. This keeps a later login from picking up a management
command and prevents autossh from replaying it after a disconnect. Only
interactive attaches use the configured transport's login handoff.

Ordinary remote attaches (such as `ds myhost`) need `ds` installed on the remote host:

- With `ssh` (the default) or `autossh`, `ds` runs the remote `ds` through a
  login shell. If that shell cannot find it, the command exits 127 with
  `ds: not found on remote PATH`.
- With `et`, `ds` records the request on the remote host over `ssh`, then
  opens `et`. The remote interactive shell must run `eval "$(ds init bash)"`
  (or `zsh`, see [Shell Integration](#shell-integration)) to pick it up. A
  shell inside tmux, a login with `NO_MUX=1` or a queued command, and a
  request more than about five minutes old do not pick it up (see
  [Auto-attach on SSH login](#auto-attach-on-ssh-login)).

`-L` and `-R` cover ad-hoc forwards for one connection. For a declared set of
forwards that stays up on its own, see
[fwdports](https://github.com/cgraf78/fwdports).

### Optional local Herdr client

`ds --mux herdr workstation -c herdr-remote` runs
`herdr --remote workstation --session ds` on the calling machine. With a
session argument, it uses that exact name instead. The running shells,
agents, and files stay on the session host. Herdr's local TUI can handle
desktop features such as [clipboard image paste](https://herdr.dev/tui/docs/persistence-remote/#remote-attach-over-ssh).
With an up-to-date Termnav paste action, WezTerm on macOS can keep `Ctrl+V`
for both ordinary paste and native Herdr screenshots. Otherwise, if your
terminal consumes that shortcut, choose a chord it forwards using
`keys.remote_image_paste`. [Herdr key settings](https://herdr.dev/tui/docs/config-reference/#keybindings)
To smoke-test the native path, copy a fresh screenshot, type `file -- `
in a remote shell, and paste. Run the command on the remote machine to
confirm the inserted path names a PNG.

Install compatible Herdr versions on both machines. Herdr may offer to
install or update an incompatible remote build. Decline if another tool
manages that installation. This mode uses local
Herdr keybindings and OpenSSH configuration, and it does not need remote
`ds` or shell auto-attach. It supports ordinary create-or-attach from a
local terminal only.
Use ordinary SSH or ET to attach with `--target`, `-L`, or `-R`.
Pass the SSH alias as the host. Select the method with `-c herdr-remote`
or a `connect*.conf` entry for that alias. Management still uses SSH and
requires remote `ds`. For example, `ds --mux herdr -l workstation` lists
Herdr sessions even when the host defaults to `herdr-remote`.

#### Carry the native connection over ET

Herdr still uses OpenSSH. If both ends of your ET connection support
`et -W` (tested with ET 7.1.1 on both ends), add a separate OpenSSH alias alongside the
working host entry:

```sshconfig
Host workstation-herdr-et
    HostName workstation.example
    User dev
    ServerAliveInterval 0
    ProxyCommand et --no-persist --close-on-hangup -W 127.0.0.1:22 dev@workstation
```

Put the alias before matching SSH proxy defaults. Carry over any host-specific
identity, certificate, and `HostKeyAlias` settings from the ordinary SSH alias.
Use the port the server's SSH daemon listens on if it differs from 22.
The separate alias lets ET handle link recovery without changing the normal
SSH keepalive. Run
`ds --mux herdr workstation-herdr-et -c herdr-remote` to join the same
named session without altering the usual `ds workstation` path.

If either end uses an older ET release such as 7.0, start
`ds --mux herdr workstation -c et -L 12222:22` in one terminal and leave
it running. In the separate SSH alias above, use
`ProxyCommand nc 127.0.0.1 12222` instead. Then start the same
`herdr-remote` command in a second terminal. The first attachment owns the
loopback forward and the second runs the local TUI.

## Shell Integration

Add to `~/.bashrc`:

```bash
eval "$(ds init bash)"
```

This provides tab completion and ET connect support.

For Zsh, add this after `compinit` in `~/.zshrc`:

```zsh
eval "$(ds init zsh)"
```

This provides Zsh completion plus the same SSH auto-attach behavior.
Completion offers configured hosts and local `:SESSION` candidates. It
queries only the [selected](#tmux-or-herdr) local multiplexer, never remote hosts.

### Auto-attach on SSH login

Set `DS_SSH_AUTO_ATTACH` **before** the `eval` line to auto-create/attach a session on SSH login, in the
multiplexer that this machine [selects](#tmux-or-herdr):

```bash
DS_SSH_AUTO_ATTACH=ds         # attach to default "ds" session
# DS_SSH_AUTO_ATTACH=dev      # attach to "dev" session instead
eval "$(ds init bash)"
```

Detaching, or ending the session, closes the connection. If the session cannot
open or ends with an error (the multiplexer is broken, or its server was
stopped), or you press Ctrl-C before it opens, the login stays in a normal shell
and says so, with the command for the other multiplexer if that is installed.
`ds` tries once per login: that shell, and shells started from it, do not attach
on their own again. The same applies to the connect handoff described below. A
server that hangs still holds the login; use `NO_MUX=1` (below) to get past it.

Skip auto-attach for a single login with `NO_MUX=1`. The older name
`NO_TMUX=1` works the same way, so existing `SetEnv` lines, `AcceptEnv`
entries, and launch wrappers keep working; either one also stops the
connect handoff below, including a Herdr request.

Auto-attach also skips a login whose terminal already has a complete input line
queued when the shell starts, so a command typed into the session (such as
Eternal Terminal's `et --command`) runs instead of being fed to tmux. Pressing
Enter or pasting a line while a slow login is still starting skips auto-attach
the same way; a partially typed line does not. This check is best-effort: ET
starts the shell before it sends the command, so a fast shell startup can still
attach first, and the command is then typed into the tmux session instead. For
a guarantee, set `NO_MUX=1` in the command session's
environment, for example with a dedicated `Host` alias in the client's
`ssh_config` that those sessions use, so interactive logins keep auto-attach:

```sshconfig
Host devbox-cmd
    HostName devbox.example.com
    SetEnv NO_MUX=1
```

ET applies `SetEnv` before starting the shell; plain `ssh` also needs a matching
`AcceptEnv NO_MUX` (or `AcceptEnv NO_TMUX` for the older name) in the server's
`sshd_config`.

The same rule applies to `ds host:session` over ET, which leaves a one-shot
handoff request on the host for the ET login to pick up. A login with
`NO_MUX=1` or a queued command leaves the request for a later login instead of
taking it: with `NO_MUX=1`, a command session that logs in first can never take
it; without it, the queued-command check is the same best-effort guard as above.
Shells inside tmux never take the request, and one more than about five minutes
old is discarded. A request left behind (for example after pressing Enter while
the ET login was still starting) can still be taken by another interactive login
outside tmux within those minutes, but not after.

## SSH Agent Link

A tmux, Herdr or Herdr Core session outlives the connection that started it, and each pane
keeps the `SSH_AUTH_SOCK` it was created with. A forwarded agent socket stops
working when its connection ends; a remote terminal server can even keep the
socket listening while every request hangs, so `ssh` and `git` stall instead of
failing. `ds` keeps one stable symlink, `~/.ssh/auth_sock` by default, aimed at
the agent of the newest attached client, and hands the link (not the client's
own socket) to the multiplexer.

- **Attaching moves the link.** Before `ds` starts or attaches a local tmux,
  Herdr or Core client, including auto-attach after an `ssh` or `et` login and the peer
  `ds` behind `ds host:session`, it points the link at that client's agent and
  exports the link for everything it starts. For tmux it also sets the link in
  the server's global environment and in every session. A Herdr server that
  `ds` starts records the link as its agent and follows later moves.

- **Plain tmux attaches** (`tmux attach`, `ssh -t host tmux attach`, terminals
  in editors) follow too once tmux runs the hook installer from its
  configuration:

  ```tmux
  run-shell 'if command -v ds >/dev/null 2>&1; then ds agent-link tmux-hooks --apply >/dev/null 2>&1; fi'
  ```

  Run it without `-b`, so the client that starts the server is seen. It sets
  `client-attached[150]`, `client-session-changed[150]`, and
  `client-detached[150]`; a reload replaces them.

  To skip that run-shell at every config load, embed the hooks as static
  lines instead. `ds agent-link tmux-hooks --print [--ds PATH]` prints the
  same hooks `--apply` installs as `set-hook -g HOOK "run-shell -b '...'"`
  lines. `PATH` defaults to this `ds`; it must be absolute or start with a
  literal `~/` (expanded by the hook's shell, so one line works for every
  home directory) and use only `A-Z a-z 0-9 . _ / + -`. The hooks call
  `ds agent-link tmux-attached x<hook_client> x<client_name>` and
  `ds agent-link tmux-detached x<hook_client>`; that argv is a stable
  interface, since static configs embed it. A client older than the one
  that last moved the link (for example one switching sessions) never moves it.
  When the client whose agent the link points at detaches, the link falls
  back to the newest remaining client whose agent answers (a local agent that
  still answers is kept).

- **Logins only repair.** With `ds init`, an interactive login on a terminal
  outside a multiplexer (not opted out with `NO_MUX=1`/`NO_TMUX=1`) repairs the
  link in the background only when its target no longer answers. A login that
  never attaches, a command session (`ssh host cmd`, scp, rsync, an `et
  --command` session with `NO_MUX`), and a non-interactive shell never move it.

- **Panes.** In an interactive shell inside tmux, Herdr, Herdr Core, screen, or Zellij,
  `ds init` switches to the link when the inherited socket is missing or gone.
  A live agent chosen on purpose (`ssh-agent zsh`, or the agent Herdr registers
  for `herdr --remote`) is kept. No process is started.

- **Checks.** A candidate must be a socket the user owns, in a directory the
  user owns, and answer `ssh-add -l` with keys within two seconds. The path is
  used as given, so a user-managed agent symlink keeps working. A forwarded
  agent never displaces a local agent that still answers, even one with no
  keys loaded yet. Anything at the link path that is not a symlink is left
  alone.

`ds agent-link status` shows the link, its target, and whether the agent
answers. An attach waits for the agent check (one round trip to the client's
agent, two seconds at most when an agent hangs), and can wait a few seconds
more while a hook holds the agent-link lock to check a hanging agent. Set `DS_AGENT_LINK` to another absolute path (for example per host
when several hosts share one home directory), or to `off` to disable all of
this. The tmux hooks read `DS_AGENT_LINK` from the tmux server's environment
(`tmux set-environment -g DS_AGENT_LINK ...`).

Limits: a client that disappears without detaching keeps the link until the
next attach or login repair. A Herdr server started outside `ds` keeps Herdr's
own agent handling; start Herdr sessions with `ds --mux herdr`. A process that
captured a direct socket before this (an older pane, an SSH ControlMaster) keeps
it until it restarts. An already running Herdr server adopts the link after a
restart, or after pointing its session's `herdr.sock.agent` at the link once.

## Session Naming

The name in an address is only a name: `ds` alone means `ds`, and `ds :dev-work`
creates or attaches to `dev-work`. Names in addresses may contain letters,
digits, dashes and underscores, and cannot start with a dash.

Earlier versions built a window layout (a profile) for some names. That is
gone: `profile-*.sh` and `profile*.conf` files are ignored and can be deleted.

## Host Resolution

User configuration lives in `$XDG_CONFIG_HOME/ds` when `XDG_CONFIG_HOME` is an
absolute path, falling back to `~/.config/ds` otherwise. All `connect*.conf`
files in that directory are read (additive).
Format: two columns — hostname (glob patterns supported) and connect method.
First match wins.

```text
# ${XDG_CONFIG_HOME:-$HOME/.config}/ds/connect.conf
myserver      autossh
dev*          ssh
localbox      -
```

See `examples/connect.conf` for a template.

## Connect Methods

`ssh` and `herdr-remote` are built-in. Other methods are `connect-<method>.sh` plugins in the
configuration directory (or bundled in `lib/plugins/`), defining
`_connect_<method>()`.

`ds` calls `_connect_<method> HOST REMOTE_CMD SESSION ACTION ARGS
ARG...`. `REMOTE_CMD` is a shell command that runs the peer `ds`, and the
trailing words are that `ds` invocation's arguments, one per parameter
(`ARGS` joins them with spaces for older plugins). Only `REMOTE_CMD`
carries the fallback for peers that predate host-first addresses; the
trailing arguments are always the current syntax. They name a multiplexer only
when the user did; without one, the peer `ds` applies its own default, so do not
set `DOTFILES_MUX` for it. A plugin that delivers the arguments unchanged can
carry `--mux herdr` or `--mux hc` and declares that with a capability function:

```bash
_connect_mymethod_supports() { [[ "$1" == herdr || "$1" == hc ]]; }
```

Without the relevant capability, an explicit Herdr or Core attach for that method fails before
connecting.
`ds` checks this by loading the plugin once more in a subshell, so keep its
top-level code to definitions. The `autossh` and `et` names need no
declaration, including a user plugin that replaces the bundled one, so a
replacement must pass the arguments through as well.

By default, management uses the host name directly as an SSH destination.
If a plugin needs its own route to the peer, it can return success for
`_connect_<method>_supports management` to handle these commands itself.
It must run the command once, return its status, and never queue it for
a later login. Handling Herdr or Core management requires both capabilities.
Return 1 for unsupported features, including unknown names. Other nonzero
statuses from the management check abort the command before connecting.

| Method | Description |
|---|---|
| `-` | Local-only, no remote connections |
| `ssh` | Standard SSH (built-in) |
| `autossh` | Auto-reconnecting SSH |
| `et` | Eternal Terminal (persistent connection) |
| `herdr-remote` | Local Herdr client over OpenSSH, with Herdr selected |
| `hc-remote` | Local hc-tui client over OpenSSH, with Herdr Core selected |

When `termnav` is on `PATH`, an attach through the built-in `ssh` method without
`--mux herdr` uses `termnav ssh` to preserve navigation back through the connection.
Without Termnav, or for management and `--no-attach`, the built-in method uses
ordinary SSH. A list runs without a terminal (`ssh -T`), so that the host's notes
stay out of it.

## Sharing

Share backends live in `lib/plugins/share-<backend>.sh` or as
`share-<backend>.sh` in the configuration directory. Config goes in the
configuration directory as `share-<backend>.conf`.

Only one session can be shared at a time. `ds -l` marks shared sessions with `[shared]`.
Automatic Upterm cleanup on kill requires a share recorded for the exact tmux
session. Use explicit `ds --unshare` to clean up older shares that only stored
a name. Literal `--target` is not a sharing selector.

### Upterm backend

Config file: `share-upterm.conf` in the configuration directory (env vars
`DS_UPTERM_*` override):

| Config key | Env var | Description |
|---|---|---|
| `server` | `DS_UPTERM_HOST` | Server `host[:port]` or `[IPv6][:port]` (default: `uptermd.upterm.dev:22`) |
| `known-hosts` | `DS_UPTERM_KNOWN_HOSTS` | Known hosts file for verification |
| `private-key` | `DS_UPTERM_PRIVATE_KEY` | SSH private key (auto-detected if unset) |
| `github-user` | `DS_UPTERM_GITHUB_USER` | Restrict access to a GitHub user |
| `authorized-keys` | `DS_UPTERM_AUTHORIZED_KEYS` | Restrict access via authorized_keys |
| `push` | `DS_UPTERM_PUSH` | `user@host` — push share info over SSH |
| `share-ttl` | `DS_UPTERM_SHARE_TTL` | seconds before share auto-expires (default: `3600`, set to `0` to disable) |

See `examples/share-upterm.conf` for a template.

When `known-hosts` is configured, DS reserves a unique private mode-`0600`
snapshot for the start, opens the configured source, and copies only through
that open descriptor. DS validates through a private regular-file hard link so
each validation pass gets an independent offset, while leaving a descriptor for
the same inode untouched for Upterm. This matters on systems where reopening
`/dev/fd/N` shares `N`'s current offset. Replacing the published snapshot path
after setup cannot substitute different trust bytes. Concurrent starts cannot
reuse or remove another start's snapshot, and failed or stopped starts retain
ownership metadata until cleanup succeeds.

Every Upterm start, including starts without `known-hosts`, holds one random
lifecycle token from preflight through shutdown. The PID, session, admin, log,
launch-gate, control, and trust state are bound to that token. A persistent
token-named supervisor holds a private control channel to the monitor that
directly parents Upterm. If the supervisor exits or is killed, channel closure
causes that monitor to stop and reap its own child. `ds --unshare` does not
signal a PID or process group recovered from a state file. Shutdown publishes a
`stopping` phase first, and another start remains blocked until the exact prior
token's cleanup has completed. Mismatched, malformed, or unverifiable state is
retained with an error rather than being adopted or deleted.

Portable Bash has no macOS-and-Linux equivalent of a parent-death signal. If
the direct-parent monitor itself is killed abruptly, DS therefore cannot prove
that the now-unowned Upterm process exited. It retains the complete lifecycle
and trust state, refuses another share, and does not report a clean stop. The
state should be removed only after the process has been verified terminated;
rebooting is the conservative recovery when that cannot be established.

The configured source must be a readable, non-symlink regular file on a
filesystem controlled by the user. DS checks the pathname before and after
opening it and rejects detectable unsafe-type changes. Bash cannot request an
atomic `O_NOFOLLOW` open, so the source path and its containing filesystem
remain trusted until the private copy completes; a same-authority writer that
can replace and restore the path or modify the opened inode within that interval
is outside this shell-only boundary. DS validates private hard links to the
copied inode, then hands Upterm an untouched descriptor for that inode through
`/dev/fd`.

DS intentionally accepts a conservative subset of Upterm's `known_hosts`
parser: blank lines; comments beginning with `#` after optional spaces or tabs;
plain case-sensitive host patterns with `*`, `?`, and `!`; OpenSSH hashed hosts;
numeric bracketed ports; the exact `@cert-authority` and `@revoked` markers; and
key records whose declared type matches a key that the installed `ssh-keygen`
can parse. Parseable records outside that subset are rejected with their line
number rather than silently interpreted differently. Keep unrelated records in
a separate file if another SSH consumer requires a broader grammar.

Supported trust consists of a directly pinned raw `ssh-ed25519` key. RSA pins
are rejected because `ssh-keyscan` cannot distinguish the RSA-SHA2 algorithms
Upterm accepts from legacy `ssh-rsa`/SHA-1. DS probes the certificate algorithms
first, then raw ED25519, and verifies the key Upterm would select. A server
advertising a host certificate is rejected because a shell-only preflight
cannot prove Upterm's CA, principal, validity, revocation, and signature checks
before launch. For the same reason, `@cert-authority` trust and direct
certificate pins are unsupported; configure the server to present a raw
ED25519 host key instead.

An `@revoked` record rejects only its exact key and, like Upterm, applies that
revocation across the file regardless of its host pattern. Missing, malformed,
unreachable, unsupported, revoked, ambiguous, or mismatched trust fails closed;
DS never rewrites the trust file from unauthenticated scan output. Review and
update changed trust out of band.

Server names must use printable ASCII URI host syntax. Use an IDNA/punycode name
instead of raw non-ASCII text. Malformed authorities are rejected before trust
checks, state creation, or Upterm launch.

#### Proxy session

When sharing, connecting clients get a plain login shell on the host. From
there they can interact with your tmux sessions non-destructively via `tmux
capture-pane` (read) and `tmux send-keys` (write) without mirroring into or
resizing your active session.

#### Share TTL

Shares expire automatically after `share-ttl` seconds (default: 1 hour). Each
watcher is bound to the lifecycle token it was created for, so an old timer
cannot stop a replacement share. Reset and shutdown use a private cooperative
request/acknowledgement rather than signaling a PID recovered from state.
Malformed or unverifiable watcher state is retained with an error. Running `ds
--share` on an already-shared session resets the timer. Set `share-ttl = 0` to
disable auto-expiry.

## State

Runtime state lives under `$XDG_STATE_HOME/ds/` when `XDG_STATE_HOME` is an
absolute path, falling back to `~/.local/state/ds/`. Set `DS_STATE_DIR` to
override the complete state directory. State directories use mode `0700`, and
handoff files use mode `0600`. The agent link keeps its origin, last mover,
attached-client, and pending-attach records there as `agent-link.*` files
(mode `0600`).

## License

MIT — see [LICENSE](LICENSE).
