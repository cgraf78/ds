# shellcheck shell=bash
# shellcheck disable=SC2317
: "${_ds_test_dir:?Run bash tests/ds-test}"
: "${_resurrect_guard:?Set by sessions.sh}"

# ---------------------------------------------------------------------------
# Tests: Usage
# ---------------------------------------------------------------------------

echo ""
echo "=== Usage ==="

result=$(_usage)
_assert_contains "usage shows local session syntax" ":SESSION" "$result"
_assert_contains "usage shows address syntax" "HOST[:SESSION]" "$result"
_assert_contains "usage shows -l" "-l" "$result"
_assert_contains "usage shows -k" "-k" "$result"
_assert_contains "usage shows --share" "--share" "$result"
_assert_contains "usage shows --unshare" "--unshare" "$result"
_assert_contains "usage shows resurrect integration" "resurrect save FILE" "$result"
_assert_contains "usage shows resurrect begin hook" "resurrect begin" "$result"
_assert_not_contains "usage has no profiles left" "profile" "$result"

# ---------------------------------------------------------------------------
# Tests: Argument parsing (via subprocess)
# ---------------------------------------------------------------------------

echo ""
echo "=== Argument parsing ==="

# Run ds as a subprocess with mock tmux. We test that the right tmux
# commands are invoked based on CLI args.

# Reset state for subprocess tests
export HOME="$TEST_HOME"
export MOCK_SESSIONS=""
export MOCK_TMUX_LS=""
unset DS_SOURCED

# -l flag → list action
export MOCK_TMUX_LS="ds"
export MOCK_DS_MANAGED=" ds"
result=$("$SCRIPT_DIR/../bin/ds" -l 2>&1)
_assert_contains "ds -l: lists sessions" "ds:" "$result"
export MOCK_TMUX_LS=""
export MOCK_DS_MANAGED=""

# --help flag → usage
result=$("$SCRIPT_DIR/../bin/ds" -h 2>&1)
_assert_contains "ds -h: shows usage" "HOST[:SESSION]" "$result"

# Invalid flag → error + usage
result=$("$SCRIPT_DIR/../bin/ds" --invalid 2>&1 || true)
_assert_contains "ds --invalid: shows usage" "HOST[:SESSION]" "$result"

_cli_resurrect_file=$(_tmpdir)/resurrect.txt
printf 'pane\tds\t1\n' >"$_cli_resurrect_file"
export MOCK_SESSIONS="ds"
export MOCK_DS_MANAGED=" ds"
export MOCK_DS_SHELL_NAME="bash"
"$SCRIPT_DIR/../bin/ds" resurrect save "$_cli_resurrect_file"
_assert_contains "ds resurrect save: appends metadata" $'ds-v1\tds\tbash' \
  "$(cat "$_cli_resurrect_file")"
_reset_tmux_log
"$SCRIPT_DIR/../bin/ds" resurrect restore "$_cli_resurrect_file"
_assert_contains "ds resurrect restore: restores metadata" \
  "tmux set-environment -t \$1 DS_MANAGED 1" "$(_tmux_log)"
_reset_tmux_log
"$SCRIPT_DIR/../bin/ds" resurrect begin
_assert_contains "ds resurrect begin: publishes lifecycle marker" \
  "$_resurrect_guard set-option -g @ds_resurrect_restoring_at 1234567890" "$(_tmux_log)"
result=$("$SCRIPT_DIR/../bin/ds" resurrect save 2>&1 || true)
_assert_contains "ds resurrect save: requires a snapshot" \
  "requires a snapshot file" "$result"
result=$("$SCRIPT_DIR/../bin/ds" resurrect restore one two 2>&1 || true)
_assert_contains "ds resurrect restore: rejects extra arguments" \
  "takes at most one snapshot file" "$result"
_cli_option_path_dir=$(_tmpdir)
printf 'ds-v1\tds\tbash\n' >"$_cli_option_path_dir/@snapshot"
_reset_tmux_log
(
  cd "$_cli_option_path_dir"
  "$SCRIPT_DIR/../bin/ds" resurrect restore '@snapshot'
)
_assert_contains "ds resurrect restore: consumes @-prefixed file literally" \
  "tmux set-environment -t \$1 DS_MANAGED 1" "$(_tmux_log)"
export MOCK_SESSIONS=""
export MOCK_DS_MANAGED=""
unset MOCK_DS_SHELL_NAME

# -l with no sessions
result=$("$SCRIPT_DIR/../bin/ds" -l 2>&1)
_assert_contains "ds -l empty: shows message" "no active tmux sessions" "$result"

# Any name is only a name
_reset_tmux_log
result=$("$SCRIPT_DIR/../bin/ds" :foobar 2>&1 || true)
_assert_contains "ds :foobar: creates that session" "-s foobar" "$(_tmux_log)"

# -k with nonexistent session
result=$("$SCRIPT_DIR/../bin/ds" -k :nosuch 2>&1 || true)
_assert_contains "ds -k :nosuch: error" "no session" "$result"

# -k without session name requires a target (not inside tmux)
result=$("$SCRIPT_DIR/../bin/ds" -k 2>&1 || true)
_assert_contains "ds -k (no target): requires session name" "not inside tmux" "$result"

# --killall with no sessions
result=$("$SCRIPT_DIR/../bin/ds" --killall 2>&1)
_assert_contains "ds --killall empty: shows message" "no active ds sessions" "$result"

# -c without argument → error
result=$("$SCRIPT_DIR/../bin/ds" -c 2>&1 || true)
_assert_contains "ds -c (no arg): requires argument" "requires an argument" "$result"

# --share-via without argument → error
result=$("$SCRIPT_DIR/../bin/ds" --share-via 2>&1 || true)
_assert_contains "ds --share-via (no arg): requires argument" "requires an argument" "$result"

# --killall with session name → error
result=$("$SCRIPT_DIR/../bin/ds" --killall :dev 2>&1 || true)
_assert_contains "ds --killall :dev: rejects session name" "does not take a session name" "$result"

# -c without a host → error
result=$("$SCRIPT_DIR/../bin/ds" -c autossh :dev 2>&1 || true)
_assert_contains "ds -c without a host: requires remote host" "requires a remote host" "$result"

# -L without argument → error
result=$("$SCRIPT_DIR/../bin/ds" -L 2>&1 || true)
_assert_contains "ds -L (no arg): requires argument" "requires an argument" "$result"

# -L with invalid format → error
result=$("$SCRIPT_DIR/../bin/ds" -L 3011 server1 2>&1 || true)
_assert_contains "ds -L 3011: rejects bad format" "invalid forward spec" "$result"

result=$("$SCRIPT_DIR/../bin/ds" --forward foo:bar server1 2>&1 || true)
_assert_contains "ds --forward non-numeric: rejects" "invalid forward spec" "$result"

# -L without a host → error
result=$("$SCRIPT_DIR/../bin/ds" -L 3011:3011 2>&1 || true)
_assert_contains "ds -L without a host: requires remote host" "requires a remote host" "$result"

# -R without argument → error
result=$("$SCRIPT_DIR/../bin/ds" -R 2>&1 || true)
_assert_contains "ds -R (no arg): requires argument" "requires an argument" "$result"

# -R with invalid format → error
result=$("$SCRIPT_DIR/../bin/ds" -R 2222 server1 2>&1 || true)
_assert_contains "ds -R 2222: rejects bad format" "invalid forward spec" "$result"

# -R without a host → error
result=$("$SCRIPT_DIR/../bin/ds" -R 2222:3333 2>&1 || true)
_assert_contains "ds -R without a host: requires remote host" "requires a remote host" "$result"

# -l with session name → error
result=$("$SCRIPT_DIR/../bin/ds" -l :dev 2>&1 || true)
_assert_contains "ds -l :dev: rejects session name" "does not take a session name" "$result"

# init without shell arg → clear error
result=$("$SCRIPT_DIR/../bin/ds" init 2>&1 || true)
_assert_contains "ds init (no shell): requires shell name" "requires a shell name" "$result"

xdg_config_home=$(_tmpdir)
result=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="$xdg_config_home" DS_SOURCED=1 bash -c '
  source "$1"
  printf "%s" "$CONF_DIR"
' bash "$SCRIPT_DIR/../bin/ds")
_assert_eq "runtime config: honors XDG_CONFIG_HOME" "$xdg_config_home/ds" "$result"

result=$(HOME="$TEST_HOME" XDG_CONFIG_HOME=relative/config DS_SOURCED=1 bash -c '
  source "$1"
  printf "%s" "$CONF_DIR"
' bash "$SCRIPT_DIR/../bin/ds")
_assert_eq "runtime config: ignores relative XDG_CONFIG_HOME" "$TEST_HOME/.config/ds" "$result"

xdg_state_home=$(_tmpdir)
result=$(HOME="$TEST_HOME" XDG_STATE_HOME="$xdg_state_home" DS_SOURCED=1 bash -c '
  source "$1"
  printf "%s" "$DS_STATE_DIR"
' bash "$SCRIPT_DIR/../bin/ds")
_assert_eq "runtime state: honors XDG_STATE_HOME" "$xdg_state_home/ds" "$result"

result=$(HOME="$TEST_HOME" XDG_STATE_HOME=relative/state DS_SOURCED=1 bash -c '
  source "$1"
  printf "%s" "$DS_STATE_DIR"
' bash "$SCRIPT_DIR/../bin/ds")
_assert_eq "runtime state: ignores relative XDG_STATE_HOME" "$TEST_HOME/.local/state/ds" "$result"

explicit_state=$(_tmpdir)/explicit-ds
result=$(HOME="$TEST_HOME" XDG_STATE_HOME="$xdg_state_home" DS_STATE_DIR="$explicit_state" \
  DS_SOURCED=1 bash -c '
  source "$1"
  printf "%s" "$DS_STATE_DIR"
' bash "$SCRIPT_DIR/../bin/ds")
_assert_eq "runtime state: DS_STATE_DIR overrides XDG_STATE_HOME" "$explicit_state" "$result"

# shellcheck disable=SC2016 # Runtime paths expand inside the isolated shell.
result=$(env -u HOME XDG_CONFIG_HOME="$xdg_config_home" XDG_STATE_HOME="$xdg_state_home" \
  DS_STATE_DIR='' DS_SOURCED=1 bash -c '
  source "$1"
  printf "%s\n%s" "$CONF_DIR" "$DS_STATE_DIR"
' bash "$SCRIPT_DIR/../bin/ds")
_assert_eq "runtime paths: absolute XDG roots do not require HOME" \
  "$xdg_config_home/ds
$xdg_state_home/ds" "$result"

# shellcheck disable=SC2016 # Runtime paths expand inside the isolated shell.
result=$(env -u HOME XDG_CONFIG_HOME="$xdg_config_home" DS_STATE_DIR="$explicit_state" \
  DS_SOURCED=1 bash -c '
  source "$1"
  printf "%s" "$DS_STATE_DIR"
' bash "$SCRIPT_DIR/../bin/ds")
_assert_eq "runtime state: explicit override does not require HOME" "$explicit_state" "$result"

# init bash advertises bash and zsh completions
result=$("$SCRIPT_DIR/../bin/ds" init bash 2>&1)
_assert_contains "ds init bash: wraps ds invocation" 'DS_SHELL_NAME=bash command ds "$@"' "$result"
_assert_contains "ds init bash: includes bash shell names" 'compgen -W "bash zsh"' "$result"
_assert_contains "ds init bash: auto-attach requires a real terminal" 'SSH_TTY:-}' "$result"
_assert_contains "ds init bash: auto-attach probes queued input" 'if ! builtin read -t 0 2>/dev/null; then' "$result"
# shellcheck disable=SC2016 # Literal snippet text.
_assert_contains "ds init bash: handoff age check runs only when a handoff exists" \
  'if [[ $- == *i* && -f "$_ds_f" ]] &&' "$result"
_assert_contains "ds init bash: handoff TTL is five minutes" '! -mmin -5 2>/dev/null' "$result"
_assert_contains "ds init bash: emits shared connect config glob" \
  "local connect_config_glob=$(_shell_literal "$_DS_CONNECT_CONFIG_GLOB")" "$result"
_assert_contains "ds init bash: emits resolved config directory contract" \
  "local conf_dir=$(_shell_literal "$CONF_DIR")" "$result"
_assert_contains "ds init bash: emits resolved state handoff contract" \
  "_ds_f=$(_shell_literal "$DS_STATE_DIR/attach-next")" "$result"
_assert_contains "ds init bash: host completion uses shared connect glob" \
  "_ds_completion_config_files \"\$connect_config_glob\"" "$result"
bash_init_file=$(_tmpdir)/ds-init.bash
printf '%s\n' "$result" >"$bash_init_file"
set +e
bash -n "$bash_init_file" >/dev/null 2>&1
rc=$?
set -e
_assert_exit "ds init bash: generated snippet parses" 0 "$rc"

# Auto-attach must not hijack a login whose terminal already has a complete
# input line queued (e.g. ET --command typed into the pty): attaching would
# feed that line to tmux as keystrokes instead of running it. The probe must
# leave the line for the shell, and a login with nothing or only a partial
# line queued must still attach.
attach_probe_bin=$(_tmpdir)
attach_probe_dir=$(_tmpdir)
attach_probe_log="$attach_probe_dir/attach.log"
cat >"$attach_probe_bin/ds" <<'EOF'
#!/bin/sh
printf 'ATTACH %s\n' "$*" >>"${DS_ATTACH_LOG:?}"
EOF
printf '#!/bin/sh\nexit 0\n' >"$attach_probe_bin/tmux"
chmod +x "$attach_probe_bin/ds" "$attach_probe_bin/tmux"
# An open, empty FIFO is an idle stdin without a pty. /dev/null would not do:
# the probe reads EOF as queued input, so it would skip the attach.
attach_probe_fifo="$attach_probe_dir/idle.fifo"
mkfifo "$attach_probe_fifo"

# `env` arguments for an opted-in SSH login with stub ds/tmux first on PATH.
# The pty shells are truly interactive and save history on exit, so HISTFILE
# belongs to the fixture. Bash also reads INPUTRC with --noprofile and an
# explicit --rcfile, so give Readline its default bindings for queued input.
attach_probe_inputrc="$attach_probe_dir/inputrc"
: >"$attach_probe_inputrc"
attach_probe_env=(
  -u TMUX -u TMUX_PANE -u NO_TMUX -u NO_MUX
  DOTFILES_MUX=herdr
  DS_ATTACH_LOG="$attach_probe_log" DS_SSH_AUTO_ATTACH=ds SSH_CONNECTION=x
  SSH_TTY=/dev/pts/99 DS_STATE_DIR="$attach_probe_dir/state"
  ZDOTDIR="$attach_probe_dir/zdotdir" HISTFILE="$attach_probe_dir/history" TERM=dumb
  INPUTRC="$attach_probe_inputrc"
  PATH="$attach_probe_bin:/usr/bin:/bin"
)

# Run "$@" as that login with line $1 queued on stdin, or with stdin on an
# idle FIFO whose writer the test holds open when $1 is empty; stdout goes to
# $attach_probe_out and stderr to $attach_probe_err. A here-string is filled
# before the shell starts, so the
# probe cannot race it. Bounded: a probe that blocks (a regression) gets EOF
# when the FIFO writer closes at the deadline, and is killed if it lingers.
# `env` runs directly in the background so $! is the shell itself.
attach_probe_out="$attach_probe_dir/out"
attach_probe_err="$attach_probe_dir/err"
# Error text a broken snippet prints in bash or zsh. Pty output also holds the
# prompt and echoed input, so it can only be searched for these; FIFO stderr
# must be empty apart from the shell's own startup notices below.
attach_probe_error_re='attach-next|not found|No such file|Permission denied|syntax error|parse error|bad (option|pattern|substitution|math)|invalid|no such option|no matches found|error in flags|unbound variable|parameter not set'
attach_probe_noise_re='cannot set terminal process group|no job control in this shell|setlocale'

# Assert check $1: the last _attach_probe_run printed nothing on stderr except
# known shell startup notices.
_assert_attach_probe_quiet() {
  _assert_eq "$1" "" "$(grep -Ev "$attach_probe_noise_re" "$attach_probe_err" || true)"
}
_attach_probe_run() {
  local queued="$1" pid deadline=$((SECONDS + 10))
  shift
  : >"$attach_probe_log"
  exec 9<>"$attach_probe_fifo"
  if [[ -n "$queued" ]]; then
    /usr/bin/env "${attach_probe_env[@]}" "$@" <<<"$queued" >"$attach_probe_out" \
      2>"$attach_probe_err" 9>&- &
  else
    /usr/bin/env "${attach_probe_env[@]}" "$@" <"$attach_probe_fifo" >"$attach_probe_out" \
      2>"$attach_probe_err" 9>&- &
  fi
  pid=$!
  while kill -0 "$pid" 2>/dev/null && ((SECONDS < deadline)); do sleep 0.05; done
  exec 9>&-
  deadline=$((SECONDS + 2))
  while kill -0 "$pid" 2>/dev/null && ((SECONDS < deadline)); do sleep 0.05; done
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# Start login shell "$3..." on a fresh pty with $2 queued before it starts.
# pty-login.py writes the input first, so unlike `script` nothing races. Every
# case ends on its own (ds stub or `exit`), so any other outcome, including
# the harness's deadline, fails check $1.
_attach_probe_pty() {
  local desc="$1" queued="$2" rc=0
  shift 2
  : >"$attach_probe_log"
  /usr/bin/env "${attach_probe_env[@]}" "$REAL_PYTHON3" -I "$SCRIPT_DIR/pty-login.py" \
    --timeout 10 "$queued" -- "$@" >"$attach_probe_dir/pty.out" 2>"$attach_probe_dir/pty.err" ||
    rc=$?
  if ((rc != 0)); then
    _fail "$desc (pty shell exited $rc)"
    sed 's/^/    pty-login: /' "$attach_probe_dir/pty.err" >&2
  elif grep -Eq "$attach_probe_error_re" <<<"$(grep -v setlocale "$attach_probe_dir/pty.out")"; then
    _fail "$desc (snippet printed an error)"
    sed 's/^/    pty: /' "$attach_probe_dir/pty.out" >&2
  fi
}

# Check idle, queued-line, and partial-line ptys for login shell "$2...".
_assert_attach_probe_pty() {
  local label="$1" marker="$attach_probe_dir/ran" handoff="$attach_probe_dir/gen/attach-next"
  shift
  rm -f "$handoff"
  _attach_probe_pty "ds init $label: idle pty login" "" "$@"
  _assert_eq "ds init $label: SSH auto-attach leaves the choice to ds" \
    "ATTACH :ds" "$(cat "$attach_probe_log")"
  rm -f "$marker"
  _attach_probe_pty "ds init $label: queued pty login" ": >'$marker'; exit"$'\n' "$@"
  _assert_eq "ds init $label: queued pty line skips auto-attach" "" "$(cat "$attach_probe_log")"
  _assert_file_exists "ds init $label: queued pty line runs in the shell" "$marker"
  _attach_probe_pty "ds init $label: partial pty login" "echo partial" "$@"
  _assert_eq "ds init $label: partial pty line still attaches" "ATTACH :ds" \
    "$(cat "$attach_probe_log")"
  # An ET command session that logs in while `ds HOST` via ET has its
  # attach-next pending must run its command and leave the handoff alone.
  mkdir -p "$attach_probe_dir/gen"
  printf '%s\n' :dev >"$handoff"
  rm -f "$marker"
  _attach_probe_pty "ds init $label: queued pty login with a pending handoff" \
    ": >'$marker'; exit"$'\n' "$@"
  _assert_eq "ds init $label: queued pty line skips a pending handoff" "" \
    "$(cat "$attach_probe_log")"
  _assert_file_exists "ds init $label: queued pty line runs despite a pending handoff" "$marker"
  _assert_file_exists "ds init $label: queued pty line leaves the handoff pending" "$handoff"
  printf '%s\n' :dev >"$handoff"
  _attach_probe_pty "ds init $label: idle pty login with a pending handoff" "" "$@"
  _assert_eq "ds init $label: ET handoff leaves the choice to ds" \
    "ATTACH :dev" "$(cat "$attach_probe_log")"
  _assert_file_missing "ds init $label: idle pty consumes the handoff" "$handoff"
}

DS_STATE_DIR="$attach_probe_dir/gen" "$SCRIPT_DIR/../bin/ds" init bash >"$bash_init_file"
# shellcheck disable=SC2016 # $1 expands inside the test shell program.
_attach_probe_run 'echo PROBE-KEPT' "$BASH" --noprofile --norc -i \
  -c 'source "$1"; IFS= read -r _t_leftover || true; printf "LEFTOVER=[%s]\n" "$_t_leftover"' \
  bash "$bash_init_file"
_assert_contains "ds init bash: queued stdin is preserved for the shell" \
  "LEFTOVER=[echo PROBE-KEPT]" "$(cat "$attach_probe_out")"
_assert_eq "ds init bash: queued stdin skips auto-attach" "" "$(cat "$attach_probe_log")"
# shellcheck disable=SC2016 # $1 expands inside the test shell program.
_attach_probe_run "" "$BASH" --noprofile --norc -i -c 'source "$1"' bash "$bash_init_file"
_assert_eq "ds init bash: idle stdin still attaches" "ATTACH :ds" "$(cat "$attach_probe_log")"
_assert_attach_probe_quiet "ds init bash: idle login prints no snippet errors"
# shellcheck disable=SC2016 # $1 expands inside the test shell program.
_attach_probe_run "" /usr/bin/env DS_SSH_AUTO_ATTACH=work "$BASH" --noprofile --norc -i -c \
  'source "$1"' bash "$bash_init_file"
_assert_eq "ds init bash: DS_SSH_AUTO_ATTACH names the session" "ATTACH :work" "$(cat "$attach_probe_log")"
# shellcheck disable=SC2016 # $1 expands inside the test shell program.
_attach_probe_run "" /usr/bin/env TMUX=/tmp/ds-test-tmux,1,0 "$BASH" --noprofile --norc -i \
  -c 'source "$1"; printf "CONTINUED\n"' bash "$bash_init_file"
_assert_eq "ds init bash: TMUX skips auto-attach" "|CONTINUED" \
  "$(cat "$attach_probe_log")|$(cat "$attach_probe_out")"
# shellcheck disable=SC2016 # $1 expands inside the test shell program.
_attach_probe_run "" /usr/bin/env NO_TMUX=1 "$BASH" --noprofile --norc -i \
  -c 'source "$1"; printf "CONTINUED\n"' bash "$bash_init_file"
_assert_eq "ds init bash: NO_TMUX skips auto-attach" "|CONTINUED" \
  "$(cat "$attach_probe_log")|$(cat "$attach_probe_out")"
# shellcheck disable=SC2016 # $1 expands inside the test shell program.
_attach_probe_run "" /usr/bin/env NO_MUX=1 "$BASH" --noprofile --norc -i \
  -c 'source "$1"; printf "CONTINUED\n"' bash "$bash_init_file"
_assert_eq "ds init bash: NO_MUX skips auto-attach" "|CONTINUED" \
  "$(cat "$attach_probe_log")|$(cat "$attach_probe_out")"
_assert_attach_probe_quiet "ds init bash: skipped login prints no snippet errors"
if [[ -n "$REAL_PYTHON3" ]]; then
  _assert_attach_probe_pty bash "$BASH" --noprofile --rcfile "$bash_init_file" -i

  caller_inputrc="$attach_probe_dir/caller-inputrc"
  readline_marker="$attach_probe_dir/readline-command"
  printf '%s\n' '"\C-j": abort' '"\C-m": abort' >"$caller_inputrc"
  bindings=$(INPUTRC="$caller_inputrc" TERM=dumb \
    "$BASH" --noprofile --norc -ic 'bind -q abort' 2>/dev/null)
  _assert_contains "ds init bash: caller Readline control binds LF to abort" '"\C-j"' "$bindings"
  _assert_contains "ds init bash: caller Readline control binds CR to abort" '"\C-m"' "$bindings"
  printf -v readline_command ': >%q; exit\n' "$readline_marker"
  INPUTRC="$caller_inputrc" _attach_probe_pty \
    "ds init bash: queued pty login with caller Readline bindings" "$readline_command" \
    "$BASH" --noprofile --rcfile "$bash_init_file" -i
  _assert_file_exists "ds init bash: queued line runs with caller Readline settings present" \
    "$readline_marker"

  # bash 3.2 (macOS /bin/bash) has no `read -t 0` probe: it always fails
  # without reading, so the login attaches as it did before the probe.
  if [[ -x /bin/bash ]] && /bin/bash -c '((BASH_VERSINFO[0] < 4))'; then
    _attach_probe_pty "ds init bash 3: queued pty login" ": queued; exit"$'\n' \
      /bin/bash --noprofile --rcfile "$bash_init_file" -i
    _assert_eq "ds init bash 3: queued pty line still attaches" "ATTACH :ds" \
      "$(cat "$attach_probe_log")"
  else
    echo "  SKIP: /bin/bash is not bash 3 (macOS-only legacy probe case)"
  fi
else
  echo "  SKIP: python3 not installed (bash pty auto-attach)"
fi

handoff_bin=$(_tmpdir)
handoff_home=$(_tmpdir)
handoff_log=$(_tmpdir)/args.log
handoff_state="$(_tmpdir)/state dir/ds"
mkdir -p "$handoff_state"
cat >"$handoff_bin/ds" <<'EOF'
#!/usr/bin/env bash
printf 'COUNT=%s\n' "$#" >"${DS_HANDOFF_LOG:?}"
for arg in "$@"; do
  printf 'ARG=%s\n' "$arg" >>"$DS_HANDOFF_LOG"
done
EOF
chmod +x "$handoff_bin/ds"
# A PATH with the handoff's other tools but no find.
handoff_nofind_bin=$(_tmpdir)
ln -s "$(command -v rm)" "$handoff_nofind_bin/rm"
ln -s "$(command -v bash)" "$handoff_nofind_bin/bash"

# Set the mtime of file $1 to $2 seconds ago.
_age_file() {
  "$REAL_PYTHON3" -I -c 'import os, sys, time
t = time.time() - int(sys.argv[2])
os.utime(sys.argv[1], (t, t))' "$1" "$2"
}

# Check the connect handoff of shell $1 (bash or zsh, at path $3) with init
# file $2. An idle interactive login takes the handoff, without needing SSH
# variables. A login with a command queued or NO_MUX=1 or NO_TMUX=1, a shell inside tmux,
# and a non-interactive shell leave attach-next for the next login; one older
# than the TTL is dropped. Each case seeds its own attach-next.
_assert_handoff_gate() {
  local label="$1" init_file="$2" shell_path="$3" file="$handoff_state/attach-next"
  local -a interactive noninteractive
  case "$label" in
    bash)
      interactive=("$shell_path" --noprofile --norc -i -c)
      noninteractive=("$shell_path" --noprofile --norc -c)
      ;;
    zsh)
      interactive=("$shell_path" -f -i -c)
      noninteractive=("$shell_path" -f -c)
      ;;
  esac
  local -a handoff_env=(/usr/bin/env -u DS_SSH_AUTO_ATTACH -u SSH_TTY -u SSH_CONNECTION
    -u NO_MUX -u NO_TMUX HOME="$handoff_home" DS_HANDOFF_LOG="$handoff_log" PATH="$handoff_bin:/usr/bin:/bin")
  # shellcheck disable=SC2016 # $1 expands inside the test shell program.
  local queued_program='source "$1"; IFS= read -r _t_leftover || true; printf "LEFTOVER=[%s]\n" "$_t_leftover"'
  # shellcheck disable=SC2016 # $1 expands inside the test shell program.
  local idle_program='source "$1"; printf "CONTINUED\n"'

  : >"$handoff_log"
  printf '%s\n' -k 'dev work' 'dev*' >"$file"
  _attach_probe_run "" "${handoff_env[@]}" "${interactive[@]}" "$idle_program" "$label" "$init_file"
  _assert_attach_probe_quiet "ds init $label: an idle handoff login prints no snippet errors"
  _assert_eq "ds init $label: connect handoff preserves argument boundaries" \
    $'COUNT=3\nARG=-k\nARG=dev work\nARG=dev*' "$(cat "$handoff_log")"
  _assert_file_missing "ds init $label: connect handoff consumes attach-next" "$file"

  : >"$handoff_log"
  printf '%s\n' dev >"$file"
  _attach_probe_run 'echo PROBE-KEPT' "${handoff_env[@]}" "${interactive[@]}" "$queued_program" \
    "$label" "$init_file"
  _assert_attach_probe_quiet "ds init $label: a queued-command handoff login prints no snippet errors"
  _assert_eq "ds init $label: queued command skips the connect handoff" "" "$(cat "$handoff_log")"
  _assert_file_exists "ds init $label: queued command leaves attach-next pending" "$file"
  _assert_contains "ds init $label: queued command survives the handoff check" \
    "LEFTOVER=[echo PROBE-KEPT]" "$(cat "$attach_probe_out")"

  local case_env
  for case_env in NO_MUX=1 NO_MUX=yes NO_TMUX=1 NO_TMUX=yes TMUX=/tmp/ds-test-tmux,1,0 HERDR_ENV=1; do
    : >"$handoff_log"
    printf '%s\n' dev >"$file"
    _attach_probe_run "" "${handoff_env[@]}" "$case_env" "${interactive[@]}" "$idle_program" \
      "$label" "$init_file"
    _assert_attach_probe_quiet "ds init $label: a $case_env handoff login prints no snippet errors"
    _assert_eq "ds init $label: $case_env skips the connect handoff" "|CONTINUED" \
      "$(cat "$handoff_log")|$(cat "$attach_probe_out")"
    _assert_file_exists "ds init $label: $case_env leaves attach-next pending" "$file"
  done

  : >"$handoff_log"
  printf '%s\n' dev >"$file"
  _attach_probe_run "" "${handoff_env[@]}" "${noninteractive[@]}" "$idle_program" \
    "$label" "$init_file"
  _assert_attach_probe_quiet "ds init $label: a non-interactive handoff shell prints no snippet errors"
  _assert_eq "ds init $label: non-interactive shell skips the connect handoff" "|CONTINUED" \
    "$(cat "$handoff_log")|$(cat "$attach_probe_out")"
  _assert_file_exists "ds init $label: non-interactive shell leaves attach-next pending" "$file"

  # User find/rm wrappers must not drop a fresh handoff or keep a used one.
  : >"$handoff_log"
  printf '%s\n' dev >"$file"
  # shellcheck disable=SC2016 # $1 expands inside the test shell program.
  _attach_probe_run "" "${handoff_env[@]}" "${interactive[@]}" \
    'find() { return 1; }; rm() { return 0; }; source "$1"' "$label" "$init_file"
  _assert_attach_probe_quiet "ds init $label: a handoff login with find and rm functions prints no snippet errors"
  _assert_eq "ds init $label: find and rm functions do not change the handoff" \
    $'COUNT=1\nARG=dev' "$(cat "$handoff_log")"
  _assert_file_missing "ds init $label: find and rm functions do not keep attach-next" "$file"

  : >"$handoff_log"
  printf '%s\n' dev >"$file"
  touch -t 200001010000 "$file"
  _attach_probe_run "" "${handoff_env[@]}" "${interactive[@]}" "$idle_program" "$label" "$init_file"
  _assert_attach_probe_quiet "ds init $label: a stale handoff login prints no snippet errors"
  _assert_eq "ds init $label: stale connect handoff is not taken" "|CONTINUED" \
    "$(cat "$handoff_log")|$(cat "$attach_probe_out")"
  _assert_file_missing "ds init $label: stale connect handoff is dropped" "$file"

  # The TTL is about five minutes (BSD find rounds ages up a minute): three
  # minutes old is still taken, seven is dropped.
  if [[ -n "$REAL_PYTHON3" ]]; then
    : >"$handoff_log"
    printf '%s\n' dev >"$file"
    _age_file "$file" 180
    _attach_probe_run "" "${handoff_env[@]}" "${interactive[@]}" "$idle_program" "$label" "$init_file"
    _assert_attach_probe_quiet "ds init $label: a three-minute-old handoff login prints no snippet errors"
    _assert_eq "ds init $label: a three-minute-old handoff is taken" $'COUNT=1\nARG=dev' \
      "$(cat "$handoff_log")"

    : >"$handoff_log"
    printf '%s\n' dev >"$file"
    _age_file "$file" 420
    _attach_probe_run "" "${handoff_env[@]}" "${interactive[@]}" "$idle_program" "$label" "$init_file"
    _assert_attach_probe_quiet "ds init $label: a seven-minute-old handoff login prints no snippet errors"
    _assert_eq "ds init $label: a seven-minute-old handoff is dropped" "|CONTINUED" \
      "$(cat "$handoff_log")|$(cat "$attach_probe_out")"
    _assert_file_missing "ds init $label: a seven-minute-old handoff is removed" "$file"
  fi

  # Without find the age is unknown, so even an old handoff is kept and taken.
  : >"$handoff_log"
  printf '%s\n' dev >"$file"
  touch -t 200001010000 "$file"
  _attach_probe_run "" "${handoff_env[@]}" PATH="$handoff_bin:$handoff_nofind_bin" \
    "${interactive[@]}" "$idle_program" "$label" "$init_file"
  _assert_attach_probe_quiet "ds init $label: a handoff login without find prints no snippet errors"
  _assert_eq "ds init $label: without find an old handoff is still taken" $'COUNT=1\nARG=dev' \
    "$(cat "$handoff_log")"
  rm -f "$file"
}

# Check how a login of shell $1 (init file $2, path $3) ends after its session:
# with the session on status 0, in a usable shell on any other. $3 starts with
# the init file as its startup file, so a login that stays reads queued input
# only after the snippet ran; the stub ds queues nothing itself.
_assert_login_end() {
  local label="$1" init_file="$2" shell_path="$3" file="$handoff_state/attach-next" out status
  local -a interactive login_env
  case "$label" in
    bash) interactive=("$shell_path" --noprofile --norc -i -c) ;;
    zsh) interactive=("$shell_path" -f -i -c) ;;
  esac
  login_env=(/usr/bin/env -u NO_MUX -u NO_TMUX -u _DS_LOGIN_FAILED -u DOTFILES_MUX HOME="$handoff_home"
    DS_HANDOFF_LOG="$handoff_log" PATH="$login_end_bin:/usr/bin:/bin")
  # shellcheck disable=SC2016 # $1 expands inside the test shell program.
  local program='source "$1"; printf "SHELL-LIVES marker=%s left=%s\n" "${_DS_LOGIN_FAILED:-}" "$(typeset -f _ds_login)"'

  rm -f "$file"
  : >"$handoff_log"
  _attach_probe_run "" "${login_env[@]}" DS_STUB_STATUS=0 "${interactive[@]}" "$program" "$label" "$init_file"
  _assert_eq "ds init $label: a session that ends normally ends the login" "ds :ds|" \
    "$(cat "$handoff_log")|$(cat "$attach_probe_out")"
  _assert_attach_probe_quiet "ds init $label: a session that ends normally prints nothing"

  # 1: a failed start or a stopped server; 127: no ds or multiplexer; 137: killed.
  for status in 1 127 137; do
    : >"$handoff_log"
    _attach_probe_run "" "${login_env[@]}" DS_STUB_STATUS="$status" "${interactive[@]}" "$program" "$label" "$init_file"
    _assert_eq "ds init $label: status $status leaves a usable shell" "SHELL-LIVES marker=1 left=" "$(cat "$attach_probe_out")"
    _assert_contains "ds init $label: status $status says why" \
      "ds: the login session ended with status $status; this is a plain shell" "$(cat "$attach_probe_err")"
    _assert_not_contains "ds init $label: status $status offers no multiplexer that is missing" \
      'to use the other' "$(cat "$attach_probe_err")"
  done

  # With both installed, the message says how to open the same session.
  _attach_probe_run "" "${login_env[@]}" PATH="$login_both_bin:/usr/bin:/bin" DS_STUB_STATUS=1 \
    "${interactive[@]}" "$program" "$label" "$init_file"
  _assert_contains "ds init $label: a failed tmux login names Herdr" \
    'ds: to use the other multiplexer: ds --mux herdr :ds' "$(cat "$attach_probe_err")"
  _attach_probe_run "" "${login_env[@]}" DOTFILES_MUX=herdr PATH="$login_both_bin:/usr/bin:/bin" \
    DS_STUB_STATUS=1 "${interactive[@]}" "$program" "$label" "$init_file"
  _assert_contains "ds init $label: a failed login of a Herdr host names tmux" \
    'ds: to use the other multiplexer: ds --mux tmux :ds' "$(cat "$attach_probe_err")"
  printf '%s\n' --mux herdr --target 'dev work' >"$file"
  _attach_probe_run "" "${login_env[@]}" PATH="$login_both_bin:/usr/bin:/bin" DS_STUB_STATUS=1 \
    "${interactive[@]}" "$program" "$label" "$init_file"
  _assert_contains "ds init $label: a failed Herdr handoff names tmux and its session" \
    'ds: to use the other multiplexer: ds --mux tmux --target dev\ work' "$(cat "$attach_probe_err")"

  # A wrong default must leave a shell even when the startup files use set -e.
  if [[ "$label" == bash ]]; then
    _attach_probe_run "" "${login_env[@]}" DOTFILES_MUX=wrong DS_STUB_STATUS=1 \
      "${interactive[@]}" "set -e; $program" "$label" "$init_file"
    _assert_eq "ds init $label: a wrong default under set -e leaves a usable shell" \
      "SHELL-LIVES marker=1 left=" "$(cat "$attach_probe_out")"
  fi

  # Either multiplexer is enough for a login; without both it stays silent.
  : >"$handoff_log"
  _attach_probe_run "" "${login_env[@]}" PATH="$login_herdr_bin:$login_tools_bin" DS_STUB_STATUS=0 \
    "${interactive[@]}" "$program" "$label" "$init_file"
  _assert_eq "ds init $label: a login needs no tmux when Herdr is there" "ds :ds" "$(cat "$handoff_log")"
  : >"$handoff_log"
  _attach_probe_run "" "${login_env[@]}" PATH="$login_tools_bin" DS_STUB_STATUS=0 \
    "${interactive[@]}" "$program" "$label" "$init_file"
  _assert_eq "ds init $label: a login without a multiplexer opens none" "|SHELL-LIVES marker= left=" \
    "$(cat "$handoff_log")|$(cat "$attach_probe_out")"

  # A hang-up, for example tmux's `detach-client -P`, still closes the login.
  _attach_probe_run "" "${login_env[@]}" DS_STUB_STATUS=129 "${interactive[@]}" "$program" "$label" "$init_file"
  _assert_eq "ds init $label: a hang-up ends the login" "" "$(cat "$attach_probe_out")"

  # A failed handoff must not continue into the auto-attach of another session.
  : >"$handoff_log"
  printf '%s\n' :work >"$file"
  _attach_probe_run "" "${login_env[@]}" DS_STUB_STATUS=1 "${interactive[@]}" "$program" "$label" "$init_file"
  _assert_eq "ds init $label: a failed handoff does not auto-attach" "ds :work" "$(cat "$handoff_log")"
  _assert_eq "ds init $label: a failed handoff leaves a usable shell" "SHELL-LIVES marker=1 left=" "$(cat "$attach_probe_out")"

  # Shells started from that shell do not try again.
  : >"$handoff_log"
  _attach_probe_run "" "${login_env[@]}" _DS_LOGIN_FAILED=1 "${interactive[@]}" "$program" "$label" "$init_file"
  _assert_eq "ds init $label: one failed session per login" "" "$(cat "$handoff_log")"

  # Ending the login must not need other programs on PATH, or run logout files.
  : >"$handoff_log"
  _attach_probe_run "" "${login_env[@]}" PATH="$login_end_bin" DS_STUB_STATUS=0 "${interactive[@]}" "$program" "$label" "$init_file"
  _assert_eq "ds init $label: a login ends without other programs on PATH" "ds :ds|" \
    "$(cat "$handoff_log")|$(cat "$attach_probe_out")"
  if [[ -n "$REAL_PYTHON3" ]]; then
    # A real login shell. The system profile may reset PATH, so the startup
    # file sets it. A login that stays then exits with 7, which does run the
    # logout files, so their silence after a normal end means something.
    local home rc
    home=$(_tmpdir)
    {
      printf 'PATH=%q:/usr/bin:/bin\n' "$login_end_bin"
      cat "$init_file"
      printf 'exit 7\n'
    } | tee "$home/.zshrc" >"$home/.bash_profile"
    printf 'echo LOGOUT-FILE-RAN\n' | tee "$home/.zlogout" >"$home/.bash_logout"
    # Ubuntu's system zshrc runs compinit, which asks about unsafe folders.
    echo 'skip_global_compinit=1' >"$home/.zshenv"
    # A session that fails leaves the terminal's modes and the user's own
    # Ctrl-C handler as they were. `stty -g` cannot tell: macOS sets PENDIN in
    # it after each change.
    local own
    own=$(_tmpdir)
    {
      printf 'PATH=%q:/usr/bin:/bin\n' "$login_end_bin"
      printf '%s\n' "trap 'echo OWN-TRAP' INT"
      cat "$init_file"
      # shellcheck disable=SC2016 # Expands inside the login shell.
      printf '%s\n' 'case " $(stty -a | tr "\n\t" "  ") " in *" -echo "* | *" -icanon "*) ;; *) echo MODES-KEPT ;; esac' \
        'kill -INT $$' 'exit 7'
    } | tee "$own/.zshrc" >"$own/.bash_profile"
    cp "$home/.zshenv" "$own/"
    rc=0
    out=$(/usr/bin/env "${attach_probe_env[@]}" "${login_env[@]}" HOME="$own" ZDOTDIR="$own" DS_STUB_STATUS=1 \
      DS_STUB_STTY=1 "$REAL_PYTHON3" -I "$SCRIPT_DIR/pty-login.py" --timeout 10 "" -- "$shell_path" -l 2>&1) || rc=$?
    _assert_eq "ds init $label: a login goes on after a failed session that changed the terminal" 7 "$rc"
    _assert_contains "ds init $label: a failed session gives the terminal its modes back" MODES-KEPT "$out"
    _assert_contains "ds init $label: a failed session keeps the user's INT trap" OWN-TRAP "$out"
    for status in 0 1 INT; do
      rc=0
      : >"$handoff_log"
      out=$(/usr/bin/env "${attach_probe_env[@]}" "${login_env[@]}" HOME="$home" ZDOTDIR="$home" DS_STUB_STATUS="$status" \
        "$REAL_PYTHON3" -I "$SCRIPT_DIR/pty-login.py" --timeout 10 "" -- "$shell_path" -l 2>&1) || rc=$?
      _assert_eq "ds init $label: a login shell opens its session (status $status)" "ds :ds" "$(cat "$handoff_log")"
      if [[ "$status" == 0 ]]; then
        _assert_eq "ds init $label: a normal end closes the login with status 0" 0 "$rc"
        _assert_not_contains "ds init $label: a normal end runs no logout files" LOGOUT-FILE-RAN "$out"
        _assert_not_contains "ds init $label: a normal end leaves the terminal alone" $'\e[?1047l' "$out"
      else
        # INT is Ctrl-C while ds still starts. The shell must go on with the
        # rest of its startup file, which ends in `exit 7`.
        _assert_eq "ds init $label: a failed session leaves the login running (status $status)" 7 "$rc"
        _assert_contains "ds init $label: a login that stayed runs its logout files" LOGOUT-FILE-RAN "$out"
        _assert_contains "ds init $label: a failed session resets the terminal (status $status)" \
          $'\e[?1047l' "$out"
        # With extended keys left on, Ctrl-C only types text into the shell.
        _assert_contains "ds init $label: a failed session resets the keyboard (status $status)" \
          $'\e[>4m\e[=0u\e>' "$out"
      fi
    done
  fi
}

login_end_bin=$(_tmpdir)
# shellcheck disable=SC2016 # Expands inside the stub.
{
  printf '#!%s\nprintf "ds %%s\\n" "$*" >>"$DS_HANDOFF_LOG"\n' "$BASH"
  # A client that dies leaves the terminal in its own modes.
  printf '[[ -z "${DS_STUB_STTY:-}" ]] || stty -echo -icanon\n'
  # A terminal sends Ctrl-C to the login shell and to ds alike.
  printf '[[ "${DS_STUB_STATUS:-0}" != INT ]] || kill -INT "$PPID" "$$"\nexit "${DS_STUB_STATUS:-0}"\n'
} >"$login_end_bin/ds"
printf '#!%s\nexit 0\n' "$BASH" >"$login_end_bin/tmux"
chmod +x "$login_end_bin/ds" "$login_end_bin/tmux"
# The same stub ds with both multiplexers, with Herdr alone, and with neither.
login_both_bin=$(_tmpdir)
login_herdr_bin=$(_tmpdir)
login_tools_bin=$(_tmpdir)
cp "$login_end_bin/ds" "$login_end_bin/tmux" "$login_both_bin/"
cp "$login_end_bin/tmux" "$login_both_bin/herdr"
cp "$login_end_bin/ds" "$login_tools_bin/"
cp "$login_end_bin/tmux" "$login_herdr_bin/herdr"

HOME="$handoff_home" DS_STATE_DIR="$handoff_state" "$SCRIPT_DIR/../bin/ds" init bash \
  >"$bash_init_file"
_assert_handoff_gate bash "$bash_init_file" "$BASH"
_assert_login_end bash "$bash_init_file" "$BASH"

bash_completion_home=$(_tmpdir)
bash_completion_xdg=$(_tmpdir)
HOME="$bash_completion_home" XDG_CONFIG_HOME="$bash_completion_xdg" \
  "$SCRIPT_DIR/../bin/ds" init bash >"$bash_init_file"
mkdir -p "$bash_completion_xdg/ds"
cat >"$bash_completion_xdg/ds/connect.conf" <<'EOF'
workhost ssh workhost.example
EOF
bash_completion_output=$(
  HOME="$bash_completion_home" XDG_CONFIG_HOME="$bash_completion_xdg" \
    PATH="$MOCK_BIN:$PATH" bash -c '
      source "$1"
      COMP_WORDS=(ds workh)
      COMP_CWORD=1
      _ds
      printf "%s\n" "${COMPREPLY[@]}"
    ' bash "$bash_init_file"
)
_assert_contains "ds init bash: dynamic host completion honors XDG_CONFIG_HOME" \
  "workhost" "$bash_completion_output"
# A snapshot name with a space proves file completion keeps one candidate
# per path instead of word-splitting it.
completion_snapshot_dir=$(_tmpdir)
: >"$completion_snapshot_dir/snap shot.txt"
bash_completion_output=$(
  HOME="$bash_completion_home" XDG_CONFIG_HOME="$bash_completion_xdg" \
    PATH="$MOCK_BIN:$PATH" bash -c '
      _complete() {
        COMP_WORDS=("$@")
        COMP_CWORD=$((${#COMP_WORDS[@]} - 1))
        COMPREPLY=()
        _ds
      }
      source "$1"
      _complete ds ""
      printf "top:%s\n" "${COMPREPLY[@]}"
      _complete ds resurrect ""
      printf "sub:%s\n" "${COMPREPLY[@]}"
      _complete ds resurrect save "$2/snap"
      printf "save:%s:%s\n" "${#COMPREPLY[@]}" "${COMPREPLY[@]}"
      _complete ds resurrect restore "$2/snap"
      printf "restore:%s:%s\n" "${#COMPREPLY[@]}" "${COMPREPLY[@]}"
      _complete ds resurrect begin ""
      printf "begin:%s\n" "${#COMPREPLY[@]}"
      _complete ds resurrect save "$2/snap shot.txt" ""
      printf "after-save:%s\n" "${#COMPREPLY[@]}"
      _complete ds -k :save ""
      printf "after-address:%s\n" "${COMPREPLY[@]}"
    ' bash "$bash_init_file" "$completion_snapshot_dir"
)
_assert_contains "ds init bash: completes the resurrect command" \
  "top:resurrect" "$bash_completion_output"
_assert_contains "ds init bash: completes resurrect subcommands" \
  $'sub:save\nsub:begin\nsub:restore' "$bash_completion_output"
_assert_contains "ds init bash: resurrect save completes one snapshot path" \
  "save:1:$completion_snapshot_dir/snap shot.txt" "$bash_completion_output"
_assert_contains "ds init bash: resurrect restore completes one snapshot path" \
  "restore:1:$completion_snapshot_dir/snap shot.txt" "$bash_completion_output"
_assert_contains "ds init bash: resurrect begin completes nothing" \
  $'\nbegin:0\n' "$bash_completion_output"
_assert_contains "ds init bash: resurrect save offers nothing after its path" \
  $'\nafter-save:0\n' "$bash_completion_output"
_assert_contains "ds init bash: options can follow the local session named save" \
  "after-address:--mux" "$bash_completion_output"

# init zsh emits zsh completion wiring
result=$("$SCRIPT_DIR/../bin/ds" init zsh 2>&1)
_assert_contains "ds init zsh: wraps ds invocation" 'DS_SHELL_NAME=zsh command ds "$@"' "$result"
_assert_contains "ds init zsh: defines zsh completion" 'compdef _ds ds' "$result"
_assert_contains "ds init zsh: offers both shells" 'shells=(bash zsh)' "$result"
_assert_contains "ds init zsh: auto-attach requires a real terminal" 'SSH_TTY:-}' "$result"
_assert_contains "ds init zsh: auto-attach probes queued input" 'zselect -a _ds_ready -t 0 -r 0' "$result"
# shellcheck disable=SC2016 # Literal snippet text.
_assert_contains "ds init zsh: handoff age check runs only when a handoff exists" \
  'if [[ -o interactive && -f "$_ds_f" ]] &&' "$result"
_assert_contains "ds init zsh: emits shared connect config glob" \
  "local connect_config_glob=$(_shell_literal "$_DS_CONNECT_CONFIG_GLOB")" "$result"
_assert_contains "ds init zsh: emits resolved config directory contract" \
  "local conf_dir=$(_shell_literal "$CONF_DIR")" "$result"
_assert_contains "ds init zsh: emits resolved state handoff contract" \
  "_ds_f=$(_shell_literal "$DS_STATE_DIR/attach-next")" "$result"
_assert_contains "ds init zsh: host completion uses shared connect glob" \
  "_ds_completion_config_files \"\$connect_config_glob\"" "$result"
if [[ -n "$REAL_ZSH" ]]; then
  zsh_init_file=$(_tmpdir)/ds-init.zsh
  printf '%s\n' "$result" >"$zsh_init_file"
  set +e
  "$REAL_ZSH" -n "$zsh_init_file" >/dev/null 2>&1
  rc=$?
  set -e
  _assert_exit "ds init zsh: generated snippet parses" 0 "$rc"

  HOME="$handoff_home" DS_STATE_DIR="$handoff_state" "$SCRIPT_DIR/../bin/ds" init zsh \
    >"$zsh_init_file"
  _assert_handoff_gate zsh "$zsh_init_file" "$REAL_ZSH"
  _assert_login_end zsh "$zsh_init_file" "$REAL_ZSH"

  DS_STATE_DIR="$attach_probe_dir/gen" "$SCRIPT_DIR/../bin/ds" init zsh >"$zsh_init_file"
  # shellcheck disable=SC2016 # $1 and zsh parameters expand inside the zsh program.
  _attach_probe_run 'echo PROBE-KEPT' "$REAL_ZSH" -fic '
    reply=(caller)
    source "$1"
    IFS= read -r _t_leftover || true
    print -r -- "LEFTOVER=[$_t_leftover] REPLY=[$reply] READY=[${_ds_ready-unset}]"
  ' zsh "$zsh_init_file"
  _assert_contains "ds init zsh: queued stdin is preserved for the shell" \
    "LEFTOVER=[echo PROBE-KEPT]" "$(cat "$attach_probe_out")"
  _assert_contains "ds init zsh: queued-input probe leaves reply alone" \
    "REPLY=[caller] READY=[unset]" "$(cat "$attach_probe_out")"
  _assert_eq "ds init zsh: queued stdin skips auto-attach" "" "$(cat "$attach_probe_log")"
  # shellcheck disable=SC2016 # $1 expands inside the zsh program.
  _attach_probe_run "" "$REAL_ZSH" -fic 'source "$1"' zsh "$zsh_init_file"
  _assert_eq "ds init zsh: idle stdin still attaches" "ATTACH :ds" "$(cat "$attach_probe_log")"
  _assert_attach_probe_quiet "ds init zsh: idle login prints no snippet errors"
  # shellcheck disable=SC2016 # $1 expands inside the zsh program.
  _attach_probe_run "" /usr/bin/env DS_SSH_AUTO_ATTACH=work "$REAL_ZSH" -fic 'source "$1"' \
    zsh "$zsh_init_file"
  _assert_eq "ds init zsh: DS_SSH_AUTO_ATTACH names the session" "ATTACH :work" "$(cat "$attach_probe_log")"
  # shellcheck disable=SC2016 # $1 expands inside the zsh program.
  _attach_probe_run "" /usr/bin/env TMUX=/tmp/ds-test-tmux,1,0 "$REAL_ZSH" -fic \
    'source "$1"; print CONTINUED' zsh "$zsh_init_file"
  _assert_eq "ds init zsh: TMUX skips auto-attach" "|CONTINUED" \
    "$(cat "$attach_probe_log")|$(cat "$attach_probe_out")"
  # shellcheck disable=SC2016 # $1 expands inside the zsh program.
  _attach_probe_run "" /usr/bin/env NO_TMUX=1 "$REAL_ZSH" -fic 'source "$1"; print CONTINUED' \
    zsh "$zsh_init_file"
  _assert_eq "ds init zsh: NO_TMUX skips auto-attach" "|CONTINUED" \
    "$(cat "$attach_probe_log")|$(cat "$attach_probe_out")"
  # shellcheck disable=SC2016 # $1 expands inside the zsh program.
  _attach_probe_run "" /usr/bin/env NO_MUX=1 "$REAL_ZSH" -fic 'source "$1"; print CONTINUED' \
    zsh "$zsh_init_file"
  _assert_eq "ds init zsh: NO_MUX skips auto-attach" "|CONTINUED" \
    "$(cat "$attach_probe_log")|$(cat "$attach_probe_out")"
  _assert_attach_probe_quiet "ds init zsh: skipped login prints no snippet errors"
  # Without zsh/zselect the probe cannot run, so the login attaches as before.
  # shellcheck disable=SC2016 # $1 expands inside the zsh program.
  _attach_probe_run 'echo PROBE-KEPT' "$REAL_ZSH" -fic 'zmodload() { return 1; }; source "$1"' \
    zsh "$zsh_init_file"
  _assert_eq "ds init zsh: missing zselect falls back to attaching" "ATTACH :ds" \
    "$(cat "$attach_probe_log")"
  if [[ -n "$REAL_PYTHON3" ]]; then
    # A login reads the snippet from $ZDOTDIR/.zshrc; -d skips the global rc
    # files (only /etc/zshenv still runs) so the host's config stays out.
    mkdir -p "$attach_probe_dir/zdotdir"
    printf 'source %s\n' "$(_shell_literal "$zsh_init_file")" \
      >"$attach_probe_dir/zdotdir/.zshrc"
    _assert_attach_probe_pty zsh "$REAL_ZSH" -d -i
  else
    echo "  SKIP: python3 not installed (zsh pty auto-attach)"
  fi

  zsh_completion_home=$(_tmpdir)
  zsh_completion_xdg=$(_tmpdir)
  HOME="$zsh_completion_home" XDG_CONFIG_HOME="$zsh_completion_xdg" \
    "$SCRIPT_DIR/../bin/ds" init zsh >"$zsh_init_file"
  mkdir -p "$zsh_completion_xdg/ds"
  cat >"$zsh_completion_xdg/ds/connect.conf" <<'EOF'
workhost ssh workhost.example
dev* ssh wildcard.example
EOF
  # The inner program is zsh source code; its `$1`, `$@`, and `${...}` forms
  # must be expanded by zsh after Bash passes the generated init file path.
  # shellcheck disable=SC2016
  zsh_completion_output=$(
    HOME="$zsh_completion_home" XDG_CONFIG_HOME="$zsh_completion_xdg" \
      PATH="$MOCK_BIN:$PATH" "$REAL_ZSH" -fc '
      source "$1"
      compadd() {
        while [[ "${1:-}" == "--" ]]; do
          shift
        done
        print -r -- "$@"
      }
      _files() {
        print -r -- FILES
      }
      words=(ds workh)
      CURRENT=2
      _ds
      print -r -- --
      words=(ds "")
      CURRENT=2
      _ds
      print -r -- sub:
      words=(ds resurrect "")
      CURRENT=3
      _ds
      print -r -- save:
      words=(ds resurrect save "")
      CURRENT=4
      _ds
      print -r -- restore:
      words=(ds resurrect restore "")
      CURRENT=4
      _ds
      print -r -- begin:
      words=(ds resurrect begin "")
      CURRENT=4
      _ds
      print -r -- after-save:
      words=(ds resurrect save snap "")
      CURRENT=5
      _ds
      print -r -- session-save:
      words=(ds -k :save "")
      CURRENT=4
      _ds
    ' zsh "$zsh_init_file"
  )
  _assert_contains "ds init zsh: dynamic host completion expands glob variables" \
    "workhost" "$zsh_completion_output"
  _assert_not_contains "ds init zsh: wildcard host patterns are not completed" \
    "dev*" "$zsh_completion_output"
  _assert_contains "ds init zsh: completes the resurrect command" \
    "resurrect" "$zsh_completion_output"
  _assert_contains "ds init zsh: completes resurrect subcommands" \
    $'sub:\nsave begin restore\nsave:' "$zsh_completion_output"
  _assert_contains "ds init zsh: resurrect save completes files" \
    $'save:\nFILES\nrestore:' "$zsh_completion_output"
  _assert_contains "ds init zsh: resurrect restore completes files" \
    $'restore:\nFILES\nbegin:' "$zsh_completion_output"
  _assert_contains "ds init zsh: resurrect begin completes nothing" \
    $'begin:\nafter-save:' "$zsh_completion_output"
  _assert_contains "ds init zsh: resurrect save offers nothing after its path" \
    $'after-save:\nsession-save:' "$zsh_completion_output"
  _assert_contains "ds init zsh: options can follow the local session named save" \
    $'session-save:\n--mux' "$zsh_completion_output"
else
  echo "  SKIP: zsh not installed"
fi

# init rejects unknown shells
result=$("$SCRIPT_DIR/../bin/ds" init fish 2>&1 || true)
_assert_contains "ds init fish: unsupported shell" "supported: bash, zsh" "$result"

# init with a host address → error
result=$("$SCRIPT_DIR/../bin/ds" init bash myhost 2>&1 || true)
_assert_contains "ds init a host address: rejects remote host" "does not take a session address" "$result"

# Restore DS_SOURCED for remaining in-process tests
export DS_SOURCED=1

# ---------------------------------------------------------------------------
# Tests: Selected shell in a new session
# ---------------------------------------------------------------------------

echo ""
echo "=== Selected shell in a new session ==="

_reset_tmux_log
export MOCK_SESSIONS=""
export MOCK_DS_MANAGED=""
export DS_SHELL_NAME="zsh"
# shellcheck disable=SC2034 # _do_session reads the global.
SESSION="ds"
_do_session
log=$(_tmux_log)
_assert_contains "selected shell propagates into session" "set-environment -t \$1 DS_SHELL_NAME zsh" "$log"
_assert_contains "new-session uses shell login cmd" "new-session" "$log"
_assert_contains "new-session includes shell -l flag" " -l" "$log"
_assert_contains "default-command set to shell login cmd" "set-option -t \$1 default-command" "$log"
_assert_eq "selected shell helper resolves zsh" "zsh" "$(_shell_name)"
unset DS_SHELL_NAME

# ---------------------------------------------------------------------------
# Tests: _attach behavior
# ---------------------------------------------------------------------------

echo ""
echo "=== Attach behavior ==="

# Outside tmux: attaches to the selected session identity.
_attach_identity="12:1234567890:\$9"
_attach_guard="tmux if-shell -F -t \$9 #{==:$_DS_TMUX_IDENTITY_FORMAT,$_attach_identity}"
_reset_tmux_log
unset TMUX 2>/dev/null || true
_attach "$_attach_identity"
_assert_eq "outside tmux: guarded attach" \
  "$_attach_guard attach-session -t '\$9' run-shell 'exit 1'" "$(_tmux_log)"

# Inside tmux: the same guard wraps switch-client instead.
_reset_tmux_log
export TMUX="/tmp/tmux-test/default,12345,0"
_attach "$_attach_identity"
_assert_eq "inside tmux: guarded switch-client" \
  "$_attach_guard switch-client -t '\$9' run-shell 'exit 1'" "$(_tmux_log)"
unset TMUX

# Restore connect.conf
cat >"$CONF_DIR/connect.conf" <<'EOF'
# hostname    connect
desktop        -
fileserver           autossh
server1       ssh
EOF

# ---------------------------------------------------------------------------
# Tests: Remote command building
# ---------------------------------------------------------------------------

echo ""
echo "=== Remote command building ==="

# Install connection plugins for testing
# shellcheck disable=SC2016  # intentional — writing literal $1/$2 to file
cp "$SCRIPT_DIR/../lib/plugins/connect-autossh.sh" "$CONF_DIR/" 2>/dev/null ||
  printf '_connect_autossh() { exec autossh -M0 "$1" -t "$2"; }\n' >"$CONF_DIR/connect-autossh.sh"
cp "$SCRIPT_DIR/../lib/plugins/connect-et.sh" "$CONF_DIR/"

# Mock the optional navigation provider as well as the network transports, so
# the caller's installed Termnav cannot start relays during isolated tests.
TERMNAV_LOG="$MOCK_BIN/termnav.log"
export TERMNAV_LOG
cat >"$MOCK_BIN/termnav" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$TERMNAV_LOG"
[[ "${MOCK_TERMNAV_FAIL:-0}" == 0 ]] || exit 43
if [[ $* == 'asset-path lib/termnav/shell/herdr-attach.sh' && -n ${MOCK_HERDR_ATTACH_ASSET:-} ]]; then
    printf '%s\n' "$MOCK_HERDR_ATTACH_ASSET"
    exit
fi
[[ "${1:-}" == ssh ]] || exit 44
shift
exec ssh "$@"
MOCK
chmod +x "$MOCK_BIN/termnav"

# Mock ssh/autossh to capture args instead of connecting
cat >"$MOCK_BIN/ssh" <<'MOCK'
#!/usr/bin/env bash
# ssh is called as: ssh -t -- HOST CMD, or with -T for a list
# Skip flags/-- to find the host positional arg
_host=""
for _a in "$@"; do
    [[ "$_a" == --  ]] && continue
    [[ "$_a" == -* ]] && continue
    if [[ -z "$_host" ]]; then _host="$_a"; continue; fi
done
echo "SSH_HOST=$_host" > "${REMOTE_LOG:-/dev/null}"
echo "SSH_ARGS=$*" >> "${REMOTE_LOG:-/dev/null}"
printf 'SSH_ARG=%s\n' "$@" >> "${REMOTE_LOG:-/dev/null}"
if [[ "${MOCK_SSH_FAIL:-0}" == "1" ]]; then
    exit 42
fi
if [[ -n "${MOCK_SSH_HANDOFF_STATE:-}" && $1 != -[tT] ]]; then
    # Execute the real remote writer against a disposable peer state directory.
    [[ $# == 2 && $1 == server1 ]] || exit 45
    DS_STATE_DIR="$MOCK_SSH_HANDOFF_STATE" exec /bin/sh -c "${!#}"
fi
if [[ "${MOCK_SSH_READ_STDIN:-0}" == "1" ]]; then
    _stdin_index=0
    while IFS= read -r _stdin; do
        echo "SSH_STDIN[$_stdin_index]=$_stdin" >> "${REMOTE_LOG:-/dev/null}"
        _stdin_index=$((_stdin_index + 1))
    done
fi
MOCK
chmod +x "$MOCK_BIN/ssh"

cat >"$MOCK_BIN/autossh" <<'MOCK'
#!/usr/bin/env bash
echo "AUTOSSH_ARGS=$*" > "${REMOTE_LOG:-/dev/null}"
MOCK
chmod +x "$MOCK_BIN/autossh"

cat >"$MOCK_BIN/et" <<'MOCK'
#!/usr/bin/env bash
echo "ET_ARGS=$*" >> "${REMOTE_LOG:-/dev/null}"
printf 'ET_ARG=%s\n' "$@" >> "${REMOTE_LOG:-/dev/null}"
MOCK
chmod +x "$MOCK_BIN/et"

REMOTE_LOG="$MOCK_BIN/remote.log"
export REMOTE_LOG

# _remote calls exec, which doesn't play well with $() subshells.
# Run each test in a fresh bash process that sources ds.
# Uses timeout (Linux) or gtimeout (macOS/Homebrew) with bash fallback.
_timeout() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$@"
  else
    # bash-native fallback: run in background, kill after $1 seconds
    local secs="$1"
    shift
    "$@" &
    local pid=$!
    (
      sleep "$secs"
      kill "$pid" 2>/dev/null
    ) &
    local watchdog=$!
    wait "$pid" 2>/dev/null
    kill "$watchdog" 2>/dev/null
    wait "$watchdog" 2>/dev/null
  fi
}

_run_remote() {
  : >"$REMOTE_LOG"
  : >"$TERMNAV_LOG"
  local env_args="$1"
  _timeout 3 bash -c "
        export DS_SOURCED=1
        . '$SCRIPT_DIR/../bin/ds'
        $env_args _remote
    " 2>&1 || true
}

# Exercise the actual CLI only after installing transport doubles: an
# arbitrary session name must dispatch remotely without reaching live SSH.
: >"$REMOTE_LOG"
: >"$TERMNAV_LOG"
result=$(DS_SOURCED='' "$SCRIPT_DIR/../bin/ds" server1:myarbitrarysession 2>&1 || true)
_assert_contains "ds arbitrary remote session: reaches SSH" 'SSH_HOST=server1' "$(cat "$REMOTE_LOG")"
_assert_contains "ds arbitrary remote session: uses navigation provider" $'ssh\n-t\n--\nserver1\n' "$(cat "$TERMNAV_LOG")"

# The native Herdr launcher should bypass ds's tmux setup and state logic.
herdr_log="$MOCK_BIN/herdr.log"
export MOCK_HERDR_LOG="$herdr_log"
export MOCK_HERDR_SHELL_PID=$$
cat >"$MOCK_BIN/herdr" <<'MOCK'
#!/bin/sh
printf '%s\n' "$*" >>"$MOCK_HERDR_LOG"
case "$*" in
    'session list --json')
        printf '%s\n' "${MOCK_HERDR_SESSIONS:?}"
        ;;
    '--session ds workspace list')
        [ -f "$MOCK_HERDR_START/ready" ] || exit 1
        printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w7","label":"~"}]}}'
        ;;
    '--session ds workspace rename w7 ds')
        : >"$MOCK_HERDR_START/renamed"
        ;;
    'session attach ds')
        if [ -n "${MOCK_HERDR_START:-}" ]; then
            : >"$MOCK_HERDR_START/ready"
            if [ "${MOCK_HERDR_WAIT:-}" = 1 ]; then
                _spin=0
                while [ "$_spin" -lt 60 ]; do
                    [ ! -f "$MOCK_HERDR_START/renamed" ] || break
                    sleep 0.05
                    _spin=$((_spin + 1))
                done
            fi
        fi
        ;;
    '--session ds status server --json')
        printf '{"running":true,"socket":"%s"}\n' "${MOCK_HERDR_SOCKET:-/tmp/ds-test-herdr.sock}"
        ;;
    'pane process-info --pane wA:pB')
        printf '{"result":{"process_info":{"pane_id":"%s","shell_pid":%s}}}\n' \
            "${MOCK_HERDR_PANE:-wA:pB}" "${MOCK_HERDR_SHELL_PID:?}"
        ;;
esac
MOCK
chmod +x "$MOCK_BIN/herdr"

_run_herdr_ds() {
  : >"$herdr_log"
  : >"$TMUX_LOG"
  : >"$REMOTE_LOG"
  : >"$TERMNAV_LOG"
  herdr_rc=0
  herdr_output=$(env -u DS_SOURCED -u TMUX -u TMUX_PANE "$@" 2>&1) || herdr_rc=$?
}
ds_cli="$SCRIPT_DIR/../bin/ds"

_run_herdr_ds "$ds_cli" --mux herdr
_assert_exit "Herdr local: explicit selection works without a preference" 0 "$herdr_rc"
_assert_eq "Herdr local: bare ds means native session named ds" 'session attach ds' "$(cat "$herdr_log")"
_assert_eq "Herdr local: does not query or provision tmux" '' "$(cat "$TMUX_LOG")"

if [[ -n $REAL_PYTHON3 ]]; then
  herdr_home_login=("$BASH" --noprofile --norc -c "cd -- \"\$HOME\" || exit; exec \"\$@\"" _)
  herdr_seed_fixture=$(_tmpdir)
  _attach_probe_pty 'Herdr local: fresh bare attach' '' /usr/bin/env -u DS_SOURCED \
    PATH="$MOCK_BIN:$PATH" MOCK_HERDR_START="$herdr_seed_fixture" MOCK_HERDR_WAIT=1 \
    'MOCK_HERDR_SESSIONS={"sessions":[{"name":"default","running":false}]}' \
    "${herdr_home_login[@]}" "$ds_cli" --mux herdr
  _assert_file_exists 'Herdr local: labels the first workspace ds on creation' "$herdr_seed_fixture/renamed"
  _assert_contains 'Herdr local: sets the label through the exact named session' \
    '--session ds workspace rename w7 ds' "$(cat "$herdr_log")"

  for herdr_running in true false; do
    herdr_seed_fixture=$(_tmpdir)
    : >"$herdr_log"
    _attach_probe_pty 'Herdr local: existing default attach' '' /usr/bin/env -u DS_SOURCED \
      PATH="$MOCK_BIN:$PATH" MOCK_HERDR_START="$herdr_seed_fixture" MOCK_HERDR_WAIT=1 \
      "MOCK_HERDR_SESSIONS={\"sessions\":[{\"name\":\"ds\",\"running\":$herdr_running}]}" \
      "${herdr_home_login[@]}" "$ds_cli"
    _assert_file_exists 'Herdr local: still attaches to the existing ds session' "$herdr_seed_fixture/ready"
    _assert_eq "Herdr local: existing ds (running=$herdr_running) never relabels" \
      $'session list --json\nsession attach ds' "$(cat "$herdr_log")"
  done

  herdr_seed_fixture=$(_tmpdir)
  : >"$herdr_log"
  _attach_probe_pty 'Herdr local: launch from project' '' /usr/bin/env -u DS_SOURCED \
    PATH="$MOCK_BIN:$PATH" MOCK_HERDR_START="$herdr_seed_fixture" \
    'MOCK_HERDR_SESSIONS={"sessions":[]}' "$BASH" --noprofile --norc -c \
    "cd -- \"\$1\" || exit; shift; exec \"\$@\"" _ "$herdr_seed_fixture" "$ds_cli"
  _assert_eq 'Herdr local: keeps the project label and skips home initialization' \
    'session attach ds' "$(cat "$herdr_log")"
fi

_run_herdr_ds DOTFILES_MUX=herdr "$ds_cli" :dev-work_2
_assert_exit "Herdr local: preference selects Herdr" 0 "$herdr_rc"
_assert_eq "Herdr local: keeps the full native name" \
  'session attach dev-work_2' "$(cat "$herdr_log")"

_run_herdr_ds "$ds_cli" --mux herdr :help
_assert_exit "Herdr local: literal help name works" 0 "$herdr_rc"
_assert_eq "Herdr local: avoids native attach's help keyword" '--session help' "$(cat "$herdr_log")"

_run_herdr_ds DOTFILES_MUX=herdr MOCK_SESSIONS=ds "$ds_cli" --mux tmux :ds
_assert_exit "Herdr local: explicit tmux overrides the preference" 0 "$herdr_rc"
_assert_contains "Herdr local: explicit tmux actually attaches" 'attach-session -t' "$(cat "$TMUX_LOG")"
_assert_eq "Herdr local: explicit tmux never invokes Herdr" '' "$(cat "$herdr_log")"

_run_herdr_ds DOTFILES_MUX=herdr TMUX=/tmp/ds-test-tmux,1,0 "$ds_cli" :ds
_assert_exit "Herdr local: preference does not override an existing tmux context" 0 "$herdr_rc"
_assert_eq "Herdr local: existing tmux path does not nest Herdr" '' "$(cat "$herdr_log")"

_run_herdr_ds "$ds_cli" --mux herdr ':bad:name'
_assert_exit "Herdr local: invalid session name exits before launching" 1 "$herdr_rc"
_assert_eq "Herdr local: no native command on an invalid name" '' "$(cat "$herdr_log")"

for herdr_op in '--killall' '--no-attach' '--share' '--unshare' \
  '--share-via upterm' 'resurrect begin'; do
  read -r -a herdr_args <<<"$herdr_op"
  _run_herdr_ds "$ds_cli" --mux herdr "${herdr_args[@]}"
  _assert_exit "Herdr local: explicit Herdr rejects $herdr_op" 1 "$herdr_rc"
  _assert_eq "Herdr local: $herdr_op never reaches a multiplexer" '' "$(cat "$herdr_log" "$TMUX_LOG")"
done

_run_herdr_ds "$ds_cli" --mux herdr init bash
_assert_exit 'Herdr init: shell setup is shared by both multiplexers' 0 "$herdr_rc"
_assert_eq 'Herdr init: shell setup never probes a multiplexer' '' "$(cat "$herdr_log" "$TMUX_LOG")"

if command -v jq >/dev/null 2>&1; then
  herdr_inventory='{"sessions":[
    {"name":"default","running":false},
    {"name":"ds","running":true,"socket_path":"/tmp/ds-test-herdr.sock"},
    {"name":"project.v2","running":true,"socket_path":"/tmp/ds-test-herdr-project.sock"},
    {"name":"-h","running":true,"socket_path":"/tmp/ds-test-herdr-dash.sock"},
    {"name":"old","running":false}
  ]}'
  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" DOTFILES_MUX=herdr "$ds_cli" -l
  _assert_exit 'Herdr list: local preference lists active sessions' 0 "$herdr_rc"
  _assert_eq 'Herdr list: exact running native names only' $'ds\nproject.v2\n-h' "$herdr_output"

  # The other multiplexer's sessions are a note on stderr, never in the list.
  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" DOTFILES_MUX=herdr MOCK_TMUX_LS=$'a\nb' "$ds_cli" -l
  _assert_eq 'Herdr list: notes the tmux sessions' \
    $'ds\nproject.v2\n-h\nalso running: 2 tmux sessions; repeat with --mux tmux to list them' "$herdr_output"
  herdr_stdout=$(env -u DS_SOURCED -u TMUX -u TMUX_PANE "MOCK_HERDR_SESSIONS=$herdr_inventory" DOTFILES_MUX=herdr \
    MOCK_TMUX_LS=a "$ds_cli" -l 2>/dev/null)
  _assert_eq 'Herdr list: the note stays out of the list' $'ds\nproject.v2\n-h' "$herdr_stdout"
  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" MOCK_TMUX_LS=a "$ds_cli" -l
  _assert_contains 'tmux list: notes the Herdr sessions' \
    'also running: 3 Herdr sessions; repeat with --mux herdr to list them' "$herdr_output"
  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" MOCK_TMUX_LS=a "$ds_cli" --mux herdr -l
  _assert_eq 'Herdr list: an explicit choice has no note' $'ds\nproject.v2\n-h' "$herdr_output"
  _assert_eq 'Herdr list: an explicit choice does not inspect tmux' '' "$(cat "$TMUX_LOG")"

  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" DOTFILES_MUX=herdr \
    "$ds_cli" --mux tmux -l
  _assert_exit 'Herdr list: explicit tmux overrides local preference' 0 "$herdr_rc"
  _assert_eq 'Herdr list: explicit tmux skips Herdr inventory' '' "$(cat "$herdr_log")"

  _run_herdr_ds 'MOCK_HERDR_SESSIONS={"sessions":[]}' "$ds_cli" --mux herdr --list
  _assert_exit 'Herdr list: empty inventory is successful' 0 "$herdr_rc"
  _assert_contains 'Herdr list: empty inventory has a clear message' 'no active Herdr' "$herdr_output"

  _run_herdr_ds 'MOCK_HERDR_SESSIONS={}' "$ds_cli" --mux herdr -l
  _assert_exit 'Herdr list: malformed inventory is an error' 1 "$herdr_rc"

  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" "$ds_cli" --mux herdr --target project.v2
  _assert_exit 'Herdr target: existing native name outside bare grammar attaches' 0 "$herdr_rc"
  _assert_eq 'Herdr target: uses attach-only client mode' \
    $'session list --json\n--session project.v2 client' "$(cat "$herdr_log")"

  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" "$ds_cli" --mux herdr --target old
  _assert_exit 'Herdr target: stopped name is not restarted' 1 "$herdr_rc"
  _assert_eq 'Herdr target: stopped lookup never launches a client' 'session list --json' "$(cat "$herdr_log")"

  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" "$ds_cli" --mux herdr --target ds --no-attach
  _assert_exit 'Herdr target: existing-only no-attach checks without launching' 0 "$herdr_rc"
  _assert_eq 'Herdr target: inventory is the only command for a check' 'session list --json' "$(cat "$herdr_log")"

  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" DOTFILES_MUX=herdr "$ds_cli" -k --target -h
  _assert_exit 'Herdr kill: option-shaped native name is literal' 0 "$herdr_rc"
  _assert_eq 'Herdr kill: stops the named server without deleting saved layout' \
    $'session list --json\n--session -h server stop' "$(cat "$herdr_log")"
  _assert_eq 'Herdr kill: says what it stopped' 'stopped Herdr session -h' "$herdr_output"

  # A name that only the other multiplexer runs: a hint, and nothing happens.
  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" DOTFILES_MUX=herdr MOCK_TMUX_LS=work "$ds_cli" -k :work
  _assert_exit 'Herdr kill: a tmux name is not stopped' 1 "$herdr_rc"
  _assert_contains 'Herdr kill: a tmux name gets a hint' \
    'a tmux session named work is running; repeat the command with --mux tmux' "$herdr_output"
  _assert_not_contains 'Herdr kill: the hint spells no command to paste' 'ds -k' "$herdr_output"
  _assert_not_contains 'Herdr kill: tmux keeps its session' 'kill-session' "$(cat "$TMUX_LOG")"
  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" "$ds_cli" --target ds
  _assert_exit 'tmux target: a Herdr name is not opened' 1 "$herdr_rc"
  _assert_contains 'tmux target: a Herdr name gets a hint' \
    'a Herdr session named ds is running; repeat the command with --mux herdr' "$herdr_output"
  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" "$ds_cli" --mux tmux --target ds
  _assert_not_contains 'tmux target: an explicit choice gets no hint' 'Herdr' "$herdr_output"

  _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_inventory" "$ds_cli" --mux herdr -k :DS
  _assert_exit 'Herdr kill: case-only mismatch does not stop a server' 1 "$herdr_rc"
  _assert_eq 'Herdr kill: case-only mismatch performs only inventory lookup' 'session list --json' "$(cat "$herdr_log")"

  for herdr_leaf in herdr.sock herdr-client.sock; do
    herdr_alias_fixture=$(_tmpdir)
    ln -s "$herdr_alias_fixture/other.sock" "$herdr_alias_fixture/$herdr_leaf"
    herdr_alias_inventory=$(jq -nc --arg socket "$herdr_alias_fixture/herdr.sock" \
      '{sessions: [{name: "alias", running: true, socket_path: $socket}]}')
    _run_herdr_ds "MOCK_HERDR_SESSIONS=$herdr_alias_inventory" "$ds_cli" --mux herdr -k --target alias
    _assert_exit "Herdr kill: refuses a $herdr_leaf alias" 1 "$herdr_rc"
    _assert_eq 'Herdr kill: alias never reaches a stop' 'session list --json' "$(cat "$herdr_log")"
  done

  _run_herdr_ds "$ds_cli" --mux herdr -k
  _assert_exit 'Herdr kill: outside a pane requires an explicit session' 1 "$herdr_rc"
  _assert_eq 'Herdr kill: never guesses a default kill target' '' "$(cat "$herdr_log")"

  _run_herdr_ds DOTFILES_MUX=herdr "$ds_cli" --killall
  _assert_exit 'Herdr killall: preference must not fall through to killing tmux' 1 "$herdr_rc"
  _assert_eq 'Herdr killall: never queries either multiplexer' '' "$(cat "$herdr_log" "$TMUX_LOG")"
fi

if command -v jq >/dev/null; then
  herdr_context=(TERM_PROGRAM=herdr HERDR_ENV=1 HERDR_SESSION=ds HERDR_PANE_ID=wA:pB HERDR_SOCKET_PATH=/tmp/ds-test-herdr.sock)
  _run_herdr_ds "${herdr_context[@]}" "$ds_cli"
  _assert_exit "Herdr pane: exact same-session attach is a no-op even without launch preference" 0 "$herdr_rc"
  _assert_eq "Herdr pane: exact context is queried but never attached again" \
    $'--session ds status server --json\npane process-info --pane wA:pB' "$(cat "$herdr_log")"

  _run_herdr_ds "${herdr_context[@]}" "$ds_cli" :another
  _assert_exit "Herdr pane: different session cannot be attached while nested" 1 "$herdr_rc"
  _assert_contains 'Herdr pane: different session tells the user how to retry' \
    'Detach, then run: ds --mux herdr :another' "$herdr_output"
  _assert_not_contains "Herdr pane: no attachment to another session" 'session attach' "$(cat "$herdr_log")"

  _run_herdr_ds "${herdr_context[@]}" "MOCK_HERDR_SESSIONS=$herdr_inventory" "$ds_cli" -k
  _assert_exit 'Herdr pane: untargeted -k stops the verified current session' 0 "$herdr_rc"
  _assert_eq 'Herdr pane: current-session stop is scoped to the verified name' \
    $'--session ds status server --json\npane process-info --pane wA:pB\nsession list --json\n--session ds server stop' \
    "$(cat "$herdr_log")"

  _run_herdr_ds "${herdr_context[@]}" MOCK_HERDR_SOCKET=/tmp/different.sock "$ds_cli" -k
  _assert_exit 'Herdr pane: stale socket cannot stop anything' 1 "$herdr_rc"
  _assert_eq 'Herdr pane: stale socket never reaches a stop' '--session ds status server --json' "$(cat "$herdr_log")"

  _run_herdr_ds "${herdr_context[@]}" TMUX=/tmp/inherited-tmux,1,0 \
    "MOCK_HERDR_SESSIONS=$herdr_inventory" "$ds_cli" --list
  _assert_exit 'Herdr pane: inherited tmux env does not misroute native list' 0 "$herdr_rc"
  _assert_eq 'Herdr pane: active identity beats inherited tmux' 'session list --json' "$(cat "$herdr_log")"

  _run_herdr_ds "${herdr_context[@]}" TERM_PROGRAM=WezTerm DOTFILES_MUX=tmux MOCK_SESSIONS=ds "$ds_cli" -k :ds
  _assert_exit 'Herdr pane: a leaked context in a GUI does not redirect a tmux kill' 0 "$herdr_rc"
  _assert_eq 'Herdr pane: leaked context never queries Herdr' '' "$(cat "$herdr_log")"
  _assert_contains 'Herdr pane: leaked context leaves tmux as the selected backend' \
    'kill-session' "$(cat "$TMUX_LOG")"

  _run_herdr_ds "${herdr_context[@]}" MOCK_HERDR_SOCKET=/tmp/different.sock "$ds_cli"
  _assert_exit "Herdr pane: stale socket is rejected" 1 "$herdr_rc"
  _assert_not_contains "Herdr pane: stale socket never queries a pane" 'pane process-info' "$(cat "$herdr_log")"

  _run_herdr_ds "${herdr_context[@]}" MOCK_HERDR_SHELL_PID=4294967295 "$ds_cli"
  _assert_exit "Herdr pane: reused pane ID owned by an unrelated shell is rejected" 1 "$herdr_rc"
  _assert_not_contains "Herdr pane: an unrelated shell cannot launch another session" 'session attach' "$(cat "$herdr_log")"

  _run_herdr_ds "${herdr_context[@]}" MOCK_HERDR_PANE=wA:pC "$ds_cli"
  _assert_exit "Herdr pane: aliased pane ID is rejected" 1 "$herdr_rc"
  _assert_eq "Herdr pane: stale ID does not fall back to tmux" '' "$(cat "$TMUX_LOG")"
fi

_run_herdr_ds DOTFILES_MUX=herdr "$ds_cli" --mux herdr server1 -c ssh -L 8001:8000 -R 9000:9001
_assert_exit "Herdr SSH: default session dispatch succeeds" 0 "$herdr_rc"
_assert_contains "Herdr SSH: uses the same SSH forward argv" \
  'SSH_ARGS=-t -L 8001:localhost:8000 -R 9000:localhost:9001 -- server1' "$(cat "$REMOTE_LOG")"
_assert_contains "Herdr SSH: remote args include explicit mux and the local ds address" \
  '--mux\ herdr\ :ds' "$(cat "$REMOTE_LOG")"
_assert_eq "Herdr SSH: no need for a local Herdr binary or Termnav relay" '' "$(cat "$herdr_log" "$TERMNAV_LOG")"

_run_herdr_ds "$ds_cli" --mux herdr server1:dev-next -c ssh
_assert_exit "Herdr SSH: named session dispatch succeeds" 0 "$herdr_rc"
_assert_contains "Herdr SSH: named native session crosses SSH unchanged" \
  '--mux\ herdr\ :dev-next' "$(cat "$REMOTE_LOG")"

_run_herdr_ds HERDR_ENV=1 "$ds_cli" --mux herdr -l server1 -c ssh
_assert_exit 'Herdr SSH: remote list is allowed from a local Herdr pane' 0 "$herdr_rc"
_assert_contains 'Herdr SSH: list keeps the explicit mux on the peer' \
  '--mux\ herdr\ -l' "$(cat "$REMOTE_LOG")"
_assert_eq 'Herdr SSH: list never inspects local sessions' '' "$(cat "$herdr_log" "$TMUX_LOG")"

_run_herdr_ds "$ds_cli" --mux herdr -k --target project.v2 server1 -c ssh
_assert_exit 'Herdr SSH: exact stop dispatches safely' 0 "$herdr_rc"
_assert_contains 'Herdr SSH: stop sends the explicit mux, exact name, and action' \
  '--mux\ herdr\ -k\ --target\ project.v2' "$(cat "$REMOTE_LOG")"

_run_herdr_ds DOTFILES_MUX=herdr TMUX=/tmp/local-tmux,1,0 "$ds_cli" server1:dev -c ssh
_assert_exit 'Remote choice: an attach without --mux succeeds' 0 "$herdr_rc"
# shellcheck disable=SC2016 # The SSH mock records the %q-encoded command.
_assert_contains 'Remote choice: the host gets a plain request' 'exec\ \"\$remote_ds\"\ :dev' "$(cat "$REMOTE_LOG")"
_assert_not_contains "Remote choice: the caller's preference stays here" 'mux' "$(cat "$REMOTE_LOG")"
_assert_not_contains 'Remote choice: nothing sets a preference on the host' 'DOTFILES_MUX' "$(cat "$REMOTE_LOG")"
_assert_contains 'Remote choice: the attach uses the relay, whatever the host chooses' \
  $'ssh\n-t\n--\nserver1\n' "$(cat "$TERMNAV_LOG")"

_run_herdr_ds DOTFILES_MUX=herdr "$ds_cli" --mux tmux server1:dev -c ssh
_assert_exit 'Herdr SSH: explicit tmux still wins over the preference' 0 "$herdr_rc"
_assert_contains "Herdr SSH: ordinary tmux attach still uses the existing relay" \
  $'ssh\n-t\n--\nserver1\n' "$(cat "$TERMNAV_LOG")"
_assert_contains 'Herdr SSH: explicit tmux reaches the peer' '--mux\ tmux\ :dev' "$(cat "$REMOTE_LOG")"
# shellcheck disable=SC2016 # The SSH mock records the %q-encoded command.
_assert_contains 'Herdr SSH: a peer without --mux gets tmux another way' \
  'export\ DOTFILES_MUX=tmux\;\ exec\ \"\$remote_ds\"\ dev' "$(cat "$REMOTE_LOG")"

et_herdr_fixture=$(_tmpdir)
et_herdr_state="$et_herdr_fixture/state"
et_herdr_bin="$et_herdr_fixture/bin"
mkdir -p "$et_herdr_bin"
ln -s "$ds_cli" "$et_herdr_bin/ds"
ln -s "$BASH" "$et_herdr_bin/bash"
for et_herdr_tool in herdr tmux ssh et autossh termnav; do
  ln -s "$MOCK_BIN/$et_herdr_tool" "$et_herdr_bin/$et_herdr_tool"
done
if command -v jq >/dev/null 2>&1; then ln -s "$(command -v jq)" "$et_herdr_bin/jq"; fi
et_herdr_provider="$et_herdr_fixture/herdr-attach.sh"
et_herdr_provider_log="$et_herdr_fixture/provider.log"
cat >"$et_herdr_provider" <<'MOCK'
#!/bin/sh
printf '%s\n' "$@" >"$MOCK_HERDR_ATTACH_LOG"
exec "$@"
MOCK
chmod +x "$et_herdr_provider"
for et_herdr_shell in bash zsh; do
  if [[ $et_herdr_shell == bash ]]; then
    et_herdr_shell_bin=$BASH
    et_herdr_shell_flags=(--noprofile --norc -i)
  else
    [[ -n $REAL_ZSH ]] || continue
    et_herdr_shell_bin=$REAL_ZSH
    et_herdr_shell_flags=(-f -i)
  fi
  DS_STATE_DIR="$et_herdr_state" env -u DS_SOURCED "$ds_cli" init "$et_herdr_shell" \
    >"$et_herdr_fixture/$et_herdr_shell.init"
  _run_herdr_ds MOCK_SSH_HANDOFF_STATE="$et_herdr_state" "$ds_cli" --mux herdr \
    server1:dev-next -c et -L 8001:8000 -R 9000:9001
  _assert_exit "Herdr ET ($et_herdr_shell): dispatch succeeds" 0 "$herdr_rc"
  _assert_eq "Herdr ET ($et_herdr_shell): writes the selected mux and exact session on the peer" \
    $'--mux\nherdr\n:dev-next' "$(cat "$et_herdr_state/attach-next" 2>/dev/null || true)"
  _assert_eq "Herdr ET ($et_herdr_shell): preserves both forwards with long ET flags" \
    $'ET_ARG=--tunnel\nET_ARG=8001:8000\nET_ARG=--reversetunnel\nET_ARG=9000:9001\nET_ARG=server1' \
    "$(grep '^ET_ARG=' "$REMOTE_LOG")"
  _assert_eq "Herdr ET ($et_herdr_shell): does not attach on the initiating machine" \
    '' "$(cat "$herdr_log")"
  if [[ $herdr_rc != 0 || -z $REAL_PYTHON3 ]]; then
    continue
  fi
  et_herdr_login=(/usr/bin/env -u DS_SOURCED -u DS_SSH_AUTO_ATTACH -u SSH_TTY -u SSH_CONNECTION
    -u TMUX -u HERDR_ENV -u HERDR_PANE_ID -u NO_TMUX -u NO_MUX DOTFILES_MUX=tmux
    DS_STATE_DIR="$et_herdr_state"
    MOCK_HERDR_ATTACH_ASSET="$et_herdr_provider" MOCK_HERDR_ATTACH_LOG="$et_herdr_provider_log"
    PATH="$et_herdr_bin:/usr/bin:/bin" "$et_herdr_shell_bin" "${et_herdr_shell_flags[@]}" -c)
  # A queued command for a different login must not consume this request.
  # shellcheck disable=SC2016 # The receiver shell expands the program.
  _attach_probe_pty "Herdr ET ($et_herdr_shell): queued PTY login" $'already-queued\n' \
    "${et_herdr_login[@]}" 'source "$1"; IFS= read -r line; printf "UNCHANGED=[%s]\n" "$line"' \
    "$et_herdr_shell" "$et_herdr_fixture/$et_herdr_shell.init"
  _assert_contains "Herdr ET ($et_herdr_shell): leaves the queued line for the shell" \
    'UNCHANGED=[already-queued]' "$(cat "$attach_probe_dir/pty.out")"
  _assert_eq "Herdr ET ($et_herdr_shell): queued command never launches Herdr" '' "$(cat "$herdr_log")"
  _assert_file_exists "Herdr ET ($et_herdr_shell): queued command keeps the handoff" "$et_herdr_state/attach-next"
  : >"$et_herdr_provider_log"
  # The ET process opens an interactive terminal without injecting input. Run
  # the emitted receiver and real peer ds on just such a disposable PTY.
  # shellcheck disable=SC2016 # The receiver shell expands its own first argument.
  _attach_probe_pty "Herdr ET ($et_herdr_shell): idle PTY login" '' "${et_herdr_login[@]}" \
    'source "$1"; exit 7' "$et_herdr_shell" "$et_herdr_fixture/$et_herdr_shell.init"
  _assert_eq "Herdr ET ($et_herdr_shell): launches the exact named Herdr session once" \
    'session attach dev-next' "$(cat "$herdr_log")"
  _assert_eq "Herdr ET ($et_herdr_shell): dispatches only the peer client through the terminal provider" \
    $'herdr\nsession\nattach\ndev-next' "$(cat "$et_herdr_provider_log")"
  _assert_eq "Herdr ET ($et_herdr_shell): does not probe or start tmux on the peer" \
    '' "$(cat "$TMUX_LOG")"
  _assert_file_missing "Herdr ET ($et_herdr_shell): consumes the handoff" "$et_herdr_state/attach-next"
done

printf '%s\n' 'herdr-et-test et' >"$CONF_DIR/connect-herdr-test.conf"
_run_herdr_ds MOCK_SSH_READ_STDIN=1 "$ds_cli" --mux herdr herdr-et-test
_assert_exit "Herdr ET: honors the configured ET transport" 0 "$herdr_rc"
_assert_contains "Herdr ET: sends the default session name and mux" \
  $'SSH_STDIN[0]=--mux\nSSH_STDIN[1]=herdr\nSSH_STDIN[2]=:ds' "$(cat "$REMOTE_LOG")"
_assert_contains "Herdr ET: connects without an explicit transport flag" \
  'ET_ARGS=herdr-et-test' "$(cat "$REMOTE_LOG")"

for et_caller_mux in herdr tmux; do
  _run_herdr_ds DOTFILES_MUX="$et_caller_mux" MOCK_SSH_READ_STDIN=1 "$ds_cli" herdr-et-test
  _assert_exit "ET: a caller that prefers $et_caller_mux connects" 0 "$herdr_rc"
  _assert_eq "ET: a caller that prefers $et_caller_mux leaves the choice to the host" \
    'SSH_STDIN[0]=:ds' "$(grep '^SSH_STDIN\[' "$REMOTE_LOG")"
  _assert_contains 'ET: the host transport is unchanged' 'ET_ARGS=herdr-et-test' "$(cat "$REMOTE_LOG")"
done

# From a Herdr pane, another host may open Herdr too.
_run_herdr_ds HERDR_ENV=1 MOCK_SSH_READ_STDIN=1 "$ds_cli" --mux herdr herdr-et-test
_assert_exit 'Herdr ET: a Herdr pane can open Herdr on another host' 0 "$herdr_rc"
_assert_contains 'Herdr ET: the nested request reaches the host' 'ET_ARGS=herdr-et-test' "$(cat "$REMOTE_LOG")"

# ds asks for a terminal unless it only lists: a terminal would mix the host's
# notes into the list.
_ssh_tty_flag() {
  if [[ " $* " == *" -l "* ]]; then printf '%s' -T; else printf '%s' -t; fi
}

for et_one_shot in '-l' '-k herdr-et-test:dev' '--no-attach'; do
  read -r -a et_args <<<"$et_one_shot"
  [[ "$et_one_shot" == -k* ]] || et_args+=(herdr-et-test)
  _run_herdr_ds DOTFILES_MUX=herdr "$ds_cli" "${et_args[@]}"
  _assert_exit "Herdr preference: remote $et_one_shot keeps the default path" 0 "$herdr_rc"
  _assert_contains "Herdr preference: remote $et_one_shot bypasses configured ET" \
    "SSH_ARGS=$(_ssh_tty_flag "$et_one_shot") -- herdr-et-test" "$(cat "$REMOTE_LOG")"
  _assert_not_contains "Herdr preference: remote $et_one_shot needs explicit mux selection" \
    '--mux\ herdr' "$(cat "$REMOTE_LOG")"
done

_run_herdr_ds "$ds_cli" --mux herdr server1:dev -c autossh
_assert_exit 'Herdr autossh: interactive attach uses the bundled transport' 0 "$herdr_rc"
_assert_contains 'Herdr autossh: connect runs the explicit remote mux command' \
  '--mux\ herdr\ :dev' "$(cat "$REMOTE_LOG")"
_assert_contains 'Herdr autossh: interactive PTY behavior is preserved' \
  'AUTOSSH_ARGS=-M0 server1 -t' "$(cat "$REMOTE_LOG")"

for herdr_one_shot in '-l' '-k server1:dev' '--target dev --no-attach'; do
  read -r -a herdr_args <<<"$herdr_one_shot"
  [[ "$herdr_one_shot" == -k* ]] || herdr_args+=(server1)
  _run_herdr_ds "$ds_cli" --mux herdr "${herdr_args[@]}" -c autossh
  _assert_exit "Herdr autossh: $herdr_one_shot uses one-shot SSH" 0 "$herdr_rc"
  _assert_contains "Herdr autossh: $herdr_one_shot runs an SSH command" \
    "SSH_ARGS=$(_ssh_tty_flag "$herdr_one_shot") -- server1" "$(cat "$REMOTE_LOG")"
  _assert_not_contains 'Herdr autossh: one-shot operations cannot be replayed' 'AUTOSSH_ARGS' "$(cat "$REMOTE_LOG")"
done

_run_herdr_ds "$ds_cli" --mux herdr server1:dev -c unsupported
_assert_exit "Herdr: an unknown transport still fails closed" 1 "$herdr_rc"
_assert_contains "Herdr: an unknown transport is reported as unknown" \
  "unknown connect method 'unsupported'" "$herdr_output"
_assert_eq "Herdr: unknown transport does not connect" '' "$(cat "$REMOTE_LOG")"

# Connect plugins opt in to remote Herdr with _connect_<method>_supports.
# Each fixture records the action and the structured peer argv, bracketed so
# element boundaries and a missing --mux are visible.
for herdr_plugin in plainplug herdrplug otherplug; do
  cat >"$CONF_DIR/connect-$herdr_plugin.sh" <<'EOF'
_record_plugin_call() {
  printf 'PLUGIN_ACTION=%s\nPLUGIN_ARGV=' "$4" >"$REMOTE_LOG"
  shift 5
  printf '[%s]' "$@" >>"$REMOTE_LOG"
}
EOF
  # shellcheck disable=SC2016 # "$@" expands when ds calls the plugin.
  printf '_connect_%s() { _record_plugin_call "$@"; }\n' "$herdr_plugin" \
    >>"$CONF_DIR/connect-$herdr_plugin.sh"
done
cat >>"$CONF_DIR/connect-herdrplug.sh" <<'EOF'
_connect_herdrplug_supports() { [[ "$1" == herdr ]]; }
EOF
cat >>"$CONF_DIR/connect-otherplug.sh" <<'EOF'
_connect_otherplug_supports() { [[ "$1" == other ]]; }
EOF

_run_herdr_ds "$ds_cli" --mux herdr server1:dev -c plainplug
_assert_exit "Herdr plugin: explicit Herdr over an undeclared plugin fails closed" 1 "$herdr_rc"
_assert_contains "Herdr plugin: the refusal names the method" 'plainplug' "$herdr_output"
_assert_eq "Herdr plugin: an undeclared plugin is never called" '' "$(cat "$REMOTE_LOG")"

_run_herdr_ds "$ds_cli" --mux herdr server1:dev -c otherplug
_assert_exit "Herdr plugin: declaring another feature does not enable Herdr" 1 "$herdr_rc"
_assert_eq "Herdr plugin: a plugin declaring another feature is not called" '' "$(cat "$REMOTE_LOG")"

_run_herdr_ds DOTFILES_MUX=herdr "$ds_cli" server1:dev -c plainplug
_assert_exit "Herdr plugin: an undeclared plugin carries a request without --mux" 0 "$herdr_rc"
_assert_eq "Herdr plugin: an undeclared plugin gets a plain local address" \
  $'PLUGIN_ACTION=session\nPLUGIN_ARGV=[:dev]' "$(cat "$REMOTE_LOG")"

_run_herdr_ds DOTFILES_MUX=herdr "$ds_cli" server1:dev -c herdrplug
_assert_exit "Herdr plugin: a declared plugin carries a request without --mux" 0 "$herdr_rc"
_assert_eq "Herdr plugin: a declared plugin gets the same plain request" \
  $'PLUGIN_ACTION=session\nPLUGIN_ARGV=[:dev]' "$(cat "$REMOTE_LOG")"

_run_herdr_ds "$ds_cli" --mux herdr server1 -c herdrplug
_assert_exit "Herdr plugin: explicit Herdr over a declared plugin succeeds" 0 "$herdr_rc"
_assert_eq "Herdr plugin: the default session crosses a declared plugin" \
  $'PLUGIN_ACTION=session\nPLUGIN_ARGV=[--mux][herdr][:ds]' "$(cat "$REMOTE_LOG")"

_run_herdr_ds "$ds_cli" --mux herdr -l server1 -c herdrplug
_assert_exit "Herdr plugin: one-shot list succeeds" 0 "$herdr_rc"
_assert_contains "Herdr plugin: Herdr support alone leaves management on SSH" \
  'SSH_ARGS=-T -- server1' "$(cat "$REMOTE_LOG")"
_assert_contains "Herdr plugin: the list keeps the explicit peer mux" \
  '--mux\ herdr\ -l' "$(cat "$REMOTE_LOG")"

_run_herdr_ds "$ds_cli" --mux herdr -l server1 -c plainplug
_assert_exit "Herdr plugin: SSH management needs no plugin Herdr support" 0 "$herdr_rc"
_assert_contains "Herdr plugin: SSH carries the requested mux" '--mux\ herdr\ -l' "$(cat "$REMOTE_LOG")"

_run_herdr_ds DOTFILES_MUX=herdr "$ds_cli" --mux tmux server1:dev -c herdrplug
_assert_exit "Herdr plugin: explicit tmux still wins over a declared plugin" 0 "$herdr_rc"
_assert_eq "Herdr plugin: explicit tmux goes through a plugin" \
  $'PLUGIN_ACTION=session\nPLUGIN_ARGV=[--mux][tmux][:dev]' "$(cat "$REMOTE_LOG")"

# A declaration counts even when the plugin's last top-level command fails.
cp "$CONF_DIR/connect-herdrplug.sh" "$CONF_DIR/connect-tailfalse.sh"
cat >>"$CONF_DIR/connect-tailfalse.sh" <<'EOF'
_connect_tailfalse() { _record_plugin_call "$@"; }
_connect_tailfalse_supports() { [[ "$1" == herdr || "$1" == management ]]; }
false
EOF
_run_herdr_ds "$ds_cli" --mux herdr server1:dev -c tailfalse
_assert_exit "Herdr plugin: a failing last top-level command keeps the declaration" 0 "$herdr_rc"
_assert_eq "Herdr plugin: the declared plugin with a failing tail is called" \
  $'PLUGIN_ACTION=session\nPLUGIN_ARGV=[--mux][herdr][:dev]' "$(cat "$REMOTE_LOG")"
_run_herdr_ds "$ds_cli" --mux herdr -l server1 -c tailfalse
_assert_exit "Herdr plugin: management declaration survives a failing tail" 0 "$herdr_rc"
_assert_eq "Herdr plugin: both capabilities deliver the list to the plugin" \
  $'PLUGIN_ACTION=list\nPLUGIN_ARGV=[--mux][herdr][-l]' "$(cat "$REMOTE_LOG")"

# The capability probe must not disturb the real load. A load guard still
# sees a fresh shell, so top-level declarations (local to whichever ds
# function sources the plugin) exist when the plugin connects.
cat >"$CONF_DIR/connect-stateplug.sh" <<'EOF'
[[ -n ${STATEPLUG_LOADED:-} ]] && return 0
STATEPLUG_LOADED=1
declare -A STATEPLUG_MAP=([state]=loaded)
_connect_stateplug() { printf 'STATE=%s\n' "${STATEPLUG_MAP[state]:-UNSET}" >"$REMOTE_LOG"; }
_connect_stateplug_supports() { [[ "$1" == herdr ]]; }
EOF
_run_herdr_ds "$ds_cli" --mux herdr server1:dev -c stateplug
_assert_exit "Herdr plugin: probing a guarded plugin still connects" 0 "$herdr_rc"
_assert_eq "Herdr plugin: probing leaves a guarded plugin's declarations intact" \
  'STATE=loaded' "$(cat "$REMOTE_LOG")"

# Top-level code runs in ds's own shell once, so readonly is not redefined.
cat >"$CONF_DIR/connect-roplug.sh" <<'EOF'
readonly ROPLUG_RO=1
_connect_roplug() { printf 'RO=%s\n' "$ROPLUG_RO" >"$REMOTE_LOG"; }
_connect_roplug_supports() { [[ "$1" == herdr ]]; }
EOF
_run_herdr_ds "$ds_cli" --mux herdr server1:dev -c roplug
_assert_exit "Herdr plugin: probing a plugin with readonly state still connects" 0 "$herdr_rc"
_assert_not_contains "Herdr plugin: probing does not rerun top-level code in ds" \
  'readonly' "$herdr_output"

# A broken plugin reports its own error rather than a capability refusal.
printf '_connect_brokenplug() {\n' >"$CONF_DIR/connect-brokenplug.sh"
_run_herdr_ds "$ds_cli" --mux herdr server1:dev -c brokenplug
_assert_exit "Herdr plugin: a broken plugin fails closed" 1 "$herdr_rc"
_assert_contains "Herdr plugin: a broken plugin's own error stays visible" \
  'connect-brokenplug.sh' "$herdr_output"
cat >"$CONF_DIR/connect-failedprobe.sh" <<'EOF'
_connect_failedprobe() { echo connected >"$REMOTE_LOG"; }
_connect_failedprobe_supports() { return 127; }
EOF
for invalid_method in brokenplug failedprobe unsupported -; do
  _run_herdr_ds "$ds_cli" --killall server1 -c "$invalid_method"
  _assert_exit "management: rejects $invalid_method" 1 "$herdr_rc"
  _assert_eq "management: $invalid_method cannot fall through to SSH" '' "$(cat "$REMOTE_LOG")"
done
rm -f "$CONF_DIR"/connect-{plainplug,herdrplug,otherplug,tailfalse,stateplug,roplug,brokenplug,failedprobe}.sh
rm -f "$CONF_DIR/connect-herdr-test.conf"

# Test SSH remote dispatch
result=$(_run_remote "HOST=server1 ACTION=session SESSION=dev \
    CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "ssh remote: host" "SSH_HOST=server1" "$remote_log"
# shellcheck disable=SC2016 # The SSH mock records the %q-encoded command.
_assert_contains "ssh remote: resolves ds through PATH" 'command\ -v\ ds' "$remote_log"
# shellcheck disable=SC2016 # The assertion checks remote-shell source text.
_assert_contains "ssh remote: runs resolved ds" 'exec\ \"\$remote_ds\"' "$remote_log"
# shellcheck disable=SC2016 # The assertion checks remote-shell source text.
_assert_contains "ssh remote: passes session name" 'exec\ \"\$remote_ds\"\ :dev\ ' "$remote_log"
_assert_contains "ssh remote: defaults to bash login shell" "DS_SHELL_NAME=bash bash -lc" "$remote_log"
_assert_contains "ssh remote: bash login shell gets both opt-out names" \
  "NO_MUX=1 NO_TMUX=1 DS_SHELL_NAME=bash bash -lc" "$remote_log"

# The generated payload must honor a non-default install directory and fail
# clearly when the remote login PATH does not contain ds.
custom_remote_bin=$(_tmpdir)
missing_remote_bin=$(_tmpdir)
custom_remote_log=$(_tmpdir)/remote-ds.log
cat >"$custom_remote_bin/ds" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >"$CUSTOM_REMOTE_LOG"
EOF
chmod +x "$custom_remote_bin/ds"
remote_ds_payload=$(_remote_ds_command 'dev work' --no-attach)
CUSTOM_REMOTE_LOG="$custom_remote_log" PATH="$custom_remote_bin" \
  "$BASH" -c "$remote_ds_payload"
_assert_eq "ssh remote payload: uses custom PATH install" \
  "dev work --no-attach" "$(cat "$custom_remote_log")"

remote_missing_rc=0
remote_missing_output=$(PATH="$missing_remote_bin" "$BASH" -c "$remote_ds_payload" 2>&1) ||
  remote_missing_rc=$?
_assert_exit "ssh remote payload: missing ds exits 127" 127 "$remote_missing_rc"
_assert_contains "ssh remote payload: missing ds is actionable" \
  "ds: not found on remote PATH" "$remote_missing_output"

# A peer older than host-first addresses (a81d746) reads a bare word as a
# session and rejects `:NAME`; a current peer reads a bare word as a host.
# The payload asks the peer's own parser (`ds @x -h`) and sends the matching
# argv. Stubs model each generation: `old` predates --target and --mux,
# `mid` is the 2026-11-29..12-06 window that has both, `modern` rejects a
# leading `@`, and `recorder` exits 0 with no usage, like the stub above.
compat_bin=$(_tmpdir)
compat_log=$(_tmpdir)/peer.log
_write_compat_peer() {
  cat >"$compat_bin/ds" <<EOF
#!/bin/sh
kind=$1
case "\$kind:\$*" in
  old:@x\ -h | mid:@x\ -h)
    echo 'usage: ds [session] [@host] [options]'
    exit 0
    ;;
  old:--target\ x\ -h | old:--mux\ tmux\ -h) exit 1 ;;
  mid:--target\ x\ -h | mid:--mux\ tmux\ -h) exit 0 ;;
  modern:@x\ -h)
    echo "ds: unknown option: @x" >&2
    exit 1
    ;;
  modern:--target\ x\ -h | modern:--mux\ tmux\ -h) exit 0 ;;
esac
printf '%s\n' "\$*" >"$compat_log"
EOF
  chmod +x "$compat_bin/ds"
}
_compat_payload() { # legacy-argv needs -- modern-argv
  local -a legacy=() needs=()
  while [[ "$1" != -- ]]; do
    case "$1" in
      need=*) needs+=("${1#need=}") ;;
      *) legacy+=("$1") ;;
    esac
    shift
  done
  shift
  _DS_PEER_LEGACY_ARGS=("${legacy[@]}")
  _DS_PEER_LEGACY_NEEDS=("${needs[@]}")
  _remote_ds_command "$@"
  _DS_PEER_LEGACY_ARGS=()
  _DS_PEER_LEGACY_NEEDS=()
}
# Run payload $2 for stub kind $1 under every available login-shell family
# and assert the argv the peer received (or the refusal for `refused`).
_assert_compat_peer() {
  local kind="$1" payload="$2" expected="$3" label="$4" sh output rc
  local -a shells=("$BASH -c")
  command -v zsh >/dev/null 2>&1 && shells+=("zsh -f -c")
  _write_compat_peer "$kind"
  for sh in "${shells[@]}"; do
    rm -f "$compat_log"
    rc=0
    # stdin is a live pipe: a probe that read it would consume this line.
    output=$(printf 'stdin-sentinel\n' | PATH="$compat_bin:/usr/bin:/bin" $sh "$payload" 2>&1) || rc=$?
    if [[ "$expected" == refused ]]; then
      _assert_exit "peer compat ($label, ${sh%% *}): refusal exits 1" 1 "$rc"
      _assert_contains "peer compat ($label, ${sh%% *}): refusal names the update" \
        "predates" "$output"
      _assert_file_missing "peer compat ($label, ${sh%% *}): refused request never runs" "$compat_log"
    else
      _assert_exit "peer compat ($label, ${sh%% *}): exits 0" 0 "$rc"
      _assert_eq "peer compat ($label, ${sh%% *}): peer argv" "$expected" "$(cat "$compat_log" 2>/dev/null)"
    fi
  done
}

attach_payload=$(_compat_payload ds2 -- :ds2)
_assert_not_contains "peer compat: payload is one line for POSIX login shells" \
  "$'" "$(printf '%q' "$attach_payload")"
_assert_compat_peer old "$attach_payload" "ds2" "old peer attach gets a bare session"
_assert_compat_peer mid "$attach_payload" "ds2" "mid peer attach gets a bare session"
_assert_compat_peer modern "$attach_payload" ":ds2" "modern peer attach keeps :NAME"
_assert_compat_peer recorder "$attach_payload" ":ds2" "usage-less peer stays modern"
kill_payload=$(_compat_payload -k 'dev work' -- -k ':dev work')
_assert_compat_peer old "$kill_payload" "-k dev work" "old peer kill gets a bare session"
_assert_compat_peer modern "$kill_payload" "-k :dev work" "modern peer kill keeps :NAME"
target_payload=$(_compat_payload need=--target --target x -- --target x)
_assert_compat_peer old "$target_payload" refused "old peer refuses --target"
_assert_compat_peer mid "$target_payload" "--target x" "mid peer passes --target"
_assert_compat_peer modern "$target_payload" "--target x" "modern peer passes --target"
mux_payload=$(_compat_payload need=--mux --mux herdr :x -- --mux herdr :x)
_assert_compat_peer old "$mux_payload" refused "old peer refuses --mux"
_assert_compat_peer mid "$mux_payload" "--mux herdr :x" "mid peer passes --mux"
_assert_eq "peer compat: no legacy argv keeps the probe out" \
  "" "$(_remote_ds_command -l | grep -F '@x' || true)"

# The current parser is what the probe relies on: it must reject a leading
# `@` without printing usage, and accept the options the guards probe.
# Run the real CLI, not the sourced library (setup exports DS_SOURCED=1).
compat_home=$(_tmpdir)
_compat_cli() {
  env -u DS_SOURCED -u TMUX -u TMUX_PANE HOME="$compat_home" DS_STATE_DIR="$compat_home/state" \
    "$BASH" "$ds_cli" "$@" </dev/null
}
compat_rc=0
compat_out=$(_compat_cli @x -h 2>/dev/null) || compat_rc=$?
_assert_eq "peer compat: current ds rejects a leading @" 1 "$compat_rc"
_assert_not_contains "peer compat: current ds prints no @host usage for @x" "@host" "$compat_out"
compat_rc=0
compat_out=$(_compat_cli -h 2>/dev/null) || compat_rc=$?
_assert_exit "peer compat: control, current ds prints usage for -h" 0 "$compat_rc"
for compat_probe in '--target x -h' '--mux tmux -h'; do
  compat_rc=0
  # shellcheck disable=SC2086 # Each probe is a fixed argv.
  _compat_cli $compat_probe >/dev/null 2>&1 || compat_rc=$?
  _assert_exit "peer compat: current ds accepts $compat_probe" 0 "$compat_rc"
done

# _remote builds the legacy argv from the operand it constructs.
result=$(_run_remote "HOST=server1 ACTION=session SESSION=dev CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
# shellcheck disable=SC2016 # The assertions check remote-shell source text.
_assert_contains "peer compat: attach sends a bare legacy session" 'exec\ \"\$remote_ds\"\ dev\ \;' "$remote_log"
# shellcheck disable=SC2016
_assert_contains "peer compat: attach keeps the modern operand" 'exec\ \"\$remote_ds\"\ :dev' "$remote_log"
result=$(_run_remote "HOST=server1 ACTION=kill SESSION=dev-work CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
# shellcheck disable=SC2016
_assert_contains "peer compat: kill sends a bare legacy session" 'exec\ \"\$remote_ds\"\ -k\ dev-work\ \;' "$remote_log"
result=$(_run_remote "HOST=server1 ACTION=list CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_not_contains "peer compat: list needs no probe" '@x' "$remote_log"
result=$(_run_remote "HOST=server1 ACTION=session SESSION=dev TARGET_LITERAL=1 CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "peer compat: --target is guarded on legacy peers" 'predates\ --target' "$remote_log"
result=$(_run_remote "HOST=server1 ACTION=kill SESSION=dev TARGET_LITERAL=1 CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "peer compat: kill --target is guarded on legacy peers" 'predates\ --target' "$remote_log"
result=$(_run_remote "HOST=server1 ACTION=session CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
# shellcheck disable=SC2016
_assert_contains "peer compat: an omitted session sends the legacy default" 'exec\ \"\$remote_ds\"\ ds\ \;' "$remote_log"
result=$(_run_remote "HOST=server1 ACTION=killall CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_not_contains "peer compat: killall needs no probe" '@x' "$remote_log"
# An explicit --mux herdr needs a peer that has --mux, even when the argv
# is otherwise identical (list).
result=$(_run_remote "HOST=server1 ACTION=list MUX=herdr CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "peer compat: explicit --mux herdr list is guarded" 'predates\ --mux' "$remote_log"
result=$(_run_remote "HOST=server1 ACTION=session SESSION=dev MUX=herdr CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "peer compat: explicit --mux herdr attach is guarded" 'predates\ --mux' "$remote_log"
# Test remote prefers the invoking shell when available
result=$(_run_remote "HOST=server1 ACTION=session SESSION=dev \
    CONNECT_OVERRIDE= DS_SHELL_NAME=zsh")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "ssh remote: prefers invoking shell" "command -v zsh" "$remote_log"
_assert_contains "ssh remote: passes zsh shell env" "DS_SHELL_NAME=zsh zsh -lc" "$remote_log"
_assert_contains "ssh remote: retains bash fallback" "DS_SHELL_NAME=bash bash -lc" "$remote_log"

# Test that the peer always receives an explicitly local address.
result=$(_run_remote "HOST=server1 ACTION=session SESSION=ds \
    CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
# shellcheck disable=SC2016 # The assertion checks remote-shell source text.
_assert_contains "ssh remote default: runs resolved ds" 'exec\ \"\$remote_ds\"' "$remote_log"
_assert_contains "ssh remote default: passes ds session" ':ds' "$remote_log"

# An omitted local session still means the default remote `ds` session.
result=$(_run_remote "HOST=server1 ACTION=session CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "ssh remote omitted session: passes ds session" ':ds' "$remote_log"

# Connect plugins receive the same normalized default session for handoff.
cat >"$CONF_DIR/connect-capture.sh" <<'EOF'
_connect_capture_supports() { [[ "$1" == management ]]; }
_connect_capture() {
  printf 'PLUGIN_HOST=%s\n' "$1" >"${REMOTE_LOG:-/dev/null}"
  printf 'PLUGIN_CMD=%s\n' "$2" >>"${REMOTE_LOG:-/dev/null}"
  printf 'PLUGIN_SESSION=%s\n' "$3" >>"${REMOTE_LOG:-/dev/null}"
  printf 'PLUGIN_ACTION=%s\n' "$4" >>"${REMOTE_LOG:-/dev/null}"
  printf 'PLUGIN_ARGS=%s\n' "$5" >>"${REMOTE_LOG:-/dev/null}"
}
EOF
result=$(_run_remote "HOST=server1 ACTION=session CONNECT_OVERRIDE=capture")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "plugin remote omitted session: passes ds handoff" "PLUGIN_SESSION=ds" "$remote_log"
# shellcheck disable=SC2016 # The plugin receives the %q-encoded command.
_assert_contains "plugin remote omitted session: command resolves ds" 'command\ -v\ ds' "$remote_log"

result=$(_run_remote "HOST=server1 ACTION=list CONNECT_OVERRIDE=capture")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "plugin remote list: keeps empty session handoff" "PLUGIN_SESSION=" "$remote_log"
_assert_contains "plugin remote list: passes list args" "PLUGIN_ARGS=-l" "$remote_log"

result=$(_run_remote "HOST=server1 ACTION=killall CONNECT_OVERRIDE=capture")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "plugin remote killall: keeps empty session handoff" "PLUGIN_SESSION=" "$remote_log"
_assert_contains "plugin remote killall: passes killall args" "PLUGIN_ARGS=--killall" "$remote_log"

_run_herdr_ds "$ds_cli" --mux herdr -l server1 -c capture
_assert_exit "plugin remote: management alone cannot carry Herdr" 1 "$herdr_rc"
_assert_eq "plugin remote: missing Herdr support prevents connection" '' "$(cat "$REMOTE_LOG")"

# The bundled ET plugin hands the normalized ds arguments to the remote shell
# through attach-next. ET itself only opens the persistent interactive transport.
upterm_remote_info=$(_tmpdir)/share-info
printf '%s\n' 'ssh: ssh test@example' >"$upterm_remote_info"
: >"$REMOTE_LOG"
DS_UPTERM_PUSH=sharehost DS_SHARE_INFO_FILE="$upterm_remote_info" \
  MOCK_SSH_READ_STDIN=1 _upterm_push_share_info dev >/dev/null
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "upterm remote state: resolves XDG state on the peer" \
  'XDG_STATE_HOME' "$remote_log"
_assert_not_contains "upterm remote state: does not leak local state path" \
  "$DS_STATE_DIR" "$remote_log"
_assert_contains "upterm remote state: streams share info" \
  'SSH_STDIN[0]=ssh: ssh test@example' "$remote_log"

: >"$REMOTE_LOG"
if result=$(DS_UPTERM_PUSH=sharehost DS_SHARE_INFO_FILE="$upterm_remote_info" \
  _upterm_push_share_info '../outside' 2>&1); then
  rc=0
else
  rc=$?
fi
_assert_exit "upterm remote state: traversal session blocks push" 2 "$rc"
_assert_contains "upterm remote state: traversal push rejection is actionable" \
  "must be one non-empty basename component" "$result"
_assert_eq "upterm remote state: traversal push does not reach ssh" "" \
  "$(cat "$REMOTE_LOG" 2>/dev/null || true)"

: >"$REMOTE_LOG"
if result=$(DS_UPTERM_PUSH=sharehost _upterm_unpush_share_info '../outside' 2>&1); then
  rc=0
else
  rc=$?
fi
_assert_exit "upterm remote state: traversal session blocks remover" 2 "$rc"
_assert_contains "upterm remote state: traversal remover rejection is actionable" \
  "must be one non-empty basename component" "$result"
_assert_eq "upterm remote state: traversal remover does not reach ssh" "" \
  "$(cat "$REMOTE_LOG" 2>/dev/null || true)"

fallback_host_bin=$(_tmpdir)
cat >"$fallback_host_bin/uname" <<'EOF'
#!/bin/sh
printf '%s\n' fallback.example
EOF
chmod +x "$fallback_host_bin/uname"
result=$(PATH="$fallback_host_bin" _upterm_source_host)
_assert_eq "upterm remote state: falls back to uname when hostname is unavailable" \
  "fallback" "$result"

result=$(_run_remote "export MOCK_SSH_READ_STDIN=1; HOST=server1 ACTION=session SESSION=dev CONNECT_OVERRIDE=et")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "et remote session: seeds a local address on the peer" "SSH_STDIN[0]=:dev" "$remote_log"
_assert_contains "et remote session: opens ET transport" "ET_ARGS=server1" "$remote_log"
_assert_contains "et remote session: resolves XDG state on the peer" 'XDG_STATE_HOME' "$remote_log"
_assert_not_contains "et remote session: does not leak local state path" "$DS_STATE_DIR" "$remote_log"

remote_home=$(_tmpdir)
remote_xdg_state=$(_tmpdir)
remote_handoff_cmd=$(_remote_state_write_command attach-next)
printf '%s\n' dev --no-attach | HOME="$remote_home" XDG_STATE_HOME="$remote_xdg_state" \
  DS_STATE_DIR='' sh -c "$remote_handoff_cmd"
_assert_file_content "remote state writer: honors peer XDG_STATE_HOME" \
  $'dev\n--no-attach' "$remote_xdg_state/ds/attach-next"

printf '%s\n' dev | env -u HOME XDG_STATE_HOME="$remote_xdg_state" DS_STATE_DIR='' \
  sh -c "$remote_handoff_cmd"
_assert_file_content "remote state writer: absolute XDG state does not require peer HOME" \
  "dev" "$remote_xdg_state/ds/attach-next"

remote_fallback_home=$(_tmpdir)
printf '%s\n' dev | HOME="$remote_fallback_home" XDG_STATE_HOME=relative/state \
  DS_STATE_DIR='' sh -c "$remote_handoff_cmd"
_assert_file_content "remote state writer: ignores relative peer XDG_STATE_HOME" \
  "dev" "$remote_fallback_home/.local/state/ds/attach-next"

remote_explicit_state=$(_tmpdir)/explicit-ds
printf '%s\n' dev | HOME="$remote_home" XDG_STATE_HOME="$remote_xdg_state" \
  DS_STATE_DIR="$remote_explicit_state" sh -c "$remote_handoff_cmd"
_assert_file_content "remote state writer: honors peer DS_STATE_DIR override" \
  "dev" "$remote_explicit_state/attach-next"

directory_remote_state=$(_tmpdir)/directory-ds
mkdir -p "$directory_remote_state/attach-next"
if output=$(printf '%s\n' blocked | DS_STATE_DIR="$directory_remote_state" \
  sh -c "$remote_handoff_cmd" 2>&1); then
  rc=0
else
  rc=$?
fi
_assert_exit "remote state writer: destination directory fails closed" 1 "$rc"
_assert_contains "remote state writer: destination directory failure is actionable" \
  "remote state destination is a directory" "$output"
_assert_file_missing "remote state writer: payload is not moved inside destination directory" \
  "$directory_remote_state/attach-next/payload"

symlink_directory_remote_state=$(_tmpdir)/symlink-directory-ds
symlink_directory_target=$(_tmpdir)/symlink-target
mkdir -p "$symlink_directory_remote_state" "$symlink_directory_target"
ln -s "$symlink_directory_target" "$symlink_directory_remote_state/attach-next"
if output=$(printf '%s\n' blocked | DS_STATE_DIR="$symlink_directory_remote_state" \
  sh -c "$remote_handoff_cmd" 2>&1); then
  rc=0
else
  rc=$?
fi
_assert_exit "remote state writer: symlink-to-directory destination fails closed" 1 "$rc"
_assert_file_missing "remote state writer: payload is not moved through directory symlink" \
  "$symlink_directory_target/payload"
if [[ -L "$symlink_directory_remote_state/attach-next" ]]; then
  _pass "remote state writer: rejected directory symlink remains unchanged"
else
  _fail "remote state writer: rejected directory symlink remains unchanged"
fi

remote_tricky_state=$(_tmpdir)/tricky-ds
remote_tricky_file=$'share\'s\nstate'
remote_tricky_cmd=$(_remote_state_write_command "$remote_tricky_file")
sh -n -c "$remote_tricky_cmd"
_assert_exit "remote state writer: POSIX command parses with apostrophe and newline" 0 "$?"
printf '%s\n' shared | DS_STATE_DIR="$remote_tricky_state" sh -c "$remote_tricky_cmd"
_assert_file_content "remote state writer: preserves apostrophe and newline in filename" \
  "shared" "$remote_tricky_state/$remote_tricky_file"
remote_tricky_remove_cmd=$(_remote_state_remove_command "$remote_tricky_file")
sh -n -c "$remote_tricky_remove_cmd"
_assert_exit "remote state remover: POSIX command parses with apostrophe and newline" 0 "$?"
DS_STATE_DIR="$remote_tricky_state" sh -c "$remote_tricky_remove_cmd"
_assert_file_missing "remote state remover: preserves apostrophe and newline in filename" \
  "$remote_tricky_state/$remote_tricky_file"

if output=$(_remote_state_write_command '../outside' 2>&1); then
  rc=0
else
  rc=$?
fi
_assert_exit "remote state writer: traversal filename is rejected" 2 "$rc"
_assert_contains "remote state writer: traversal rejection is actionable" \
  "must be one non-empty basename component" "$output"

if output=$(_remote_state_remove_command 'nested/outside' 2>&1); then
  rc=0
else
  rc=$?
fi
_assert_exit "remote state remover: traversal filename is rejected" 2 "$rc"
_assert_contains "remote state remover: traversal rejection is actionable" \
  "must be one non-empty basename component" "$output"

attack_remote_state=$(_tmpdir)/attack-ds
attack_victim=$(_tmpdir)/victim
printf '%s\n' untouched >"$attack_victim"
mkdir -p "$attack_remote_state"
set +e
printf '%s\n' published | DS_STATE_DIR="$attack_remote_state" VICTIM="$attack_victim" \
  REMOTE_CMD="$remote_handoff_cmd" sh -c '
    ln -s "$VICTIM" "$DS_STATE_DIR/attach-next.$$" || exit
    eval "$REMOTE_CMD"
  '
rc=$?
set -e
_assert_exit "remote state writer: planted legacy temp symlink does not block publish" 0 "$rc"
_assert_file_content "remote state writer: planted legacy temp symlink cannot overwrite victim" \
  "untouched" "$attack_victim"
_assert_file_content "remote state writer: planted legacy temp symlink publishes payload" \
  "published" "$attack_remote_state/attach-next"
if [[ -L "$attack_remote_state/attach-next" ]]; then
  _fail "remote state writer: destination is a regular file"
else
  _pass "remote state writer: destination is a regular file"
fi

collision_remote_state=$(_tmpdir)/collision-ds
mkdir -p "$collision_remote_state"
set +e
printf '%s\n' blocked | DS_STATE_DIR="$collision_remote_state" REMOTE_CMD="$remote_handoff_cmd" \
  sh -c '
    mkdir "$DS_STATE_DIR/.ds-state.$$" || exit
    eval "$REMOTE_CMD"
  ' >/dev/null 2>&1
rc=$?
set -e
_assert_exit "remote state writer: planted private temp directory fails closed" 1 "$rc"
_assert_file_missing "remote state writer: temp collision does not publish payload" \
  "$collision_remote_state/attach-next"

chmod_remote_state=$(_tmpdir)/chmod-ds
chmod_remote_bin=$(_tmpdir)
cat >"$chmod_remote_bin/chmod" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$chmod_remote_bin/chmod"
set +e
printf '%s\n' private | DS_STATE_DIR="$chmod_remote_state" \
  PATH="$chmod_remote_bin:$PATH" sh -c "$remote_handoff_cmd" >/dev/null 2>&1
rc=$?
set -e
_assert_exit "remote state writer: state-directory chmod failure propagates" 1 "$rc"
_assert_file_missing "remote state writer: state-directory chmod failure does not publish" \
  "$chmod_remote_state/attach-next"

payload_chmod_remote_state=$(_tmpdir)/payload-chmod-ds
payload_chmod_remote_bin=$(_tmpdir)
cat >"$payload_chmod_remote_bin/chmod" <<'EOF'
#!/bin/sh
if [ "$1" = 600 ]; then
  exit 1
fi
exec "$REAL_CHMOD" "$@"
EOF
chmod +x "$payload_chmod_remote_bin/chmod"
set +e
printf '%s\n' private | DS_STATE_DIR="$payload_chmod_remote_state" REAL_CHMOD="$(command -v chmod)" \
  PATH="$payload_chmod_remote_bin:$PATH" sh -c "$remote_handoff_cmd" >/dev/null 2>&1
rc=$?
set -e
_assert_exit "remote state writer: payload chmod failure propagates" 1 "$rc"
_assert_file_missing "remote state writer: payload chmod failure does not publish" \
  "$payload_chmod_remote_state/attach-next"

failed_remote_home=$(_tmpdir)
failed_remote_bin=$(_tmpdir)
cat >"$failed_remote_bin/mv" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$failed_remote_bin/mv"
set +e
printf '%s\n' partial | HOME="$failed_remote_home" XDG_STATE_HOME='' DS_STATE_DIR='' \
  PATH="$failed_remote_bin:$PATH" sh -c "$remote_handoff_cmd"
rc=$?
set -e
_assert_exit "remote state writer: replacement failure propagates" 1 "$rc"
_assert_file_missing "remote state writer: replacement failure leaves no handoff" \
  "$failed_remote_home/.local/state/ds/attach-next"
failed_remote_residue=$(printf '%s\n' "$failed_remote_home/.local/state/ds"/.ds-state.*)
_assert_eq "remote state writer: replacement failure removes temp directory" \
  "$failed_remote_home/.local/state/ds/.ds-state.*" "$failed_remote_residue"

result=$(_run_remote "export MOCK_SSH_FAIL=1; HOST=server1 ACTION=session SESSION=dev CONNECT_OVERRIDE=et")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "et remote session: handoff failure is actionable" \
  "failed to seed ET handoff state on server1" "$result"
_assert_not_contains "et remote session: handoff failure does not open ET" \
  "ET_ARGS=" "$remote_log"
set +e
result=$(HOME="$TEST_HOME" DS_LIB_DIR="$CONF_DIR" DS_STATE_DIR="$DS_STATE_DIR" \
  DS_SOURCED='' MOCK_SSH_FAIL=1 "$SCRIPT_DIR/../bin/ds" server1:dev -c et 2>&1)
rc=$?
set -e
_assert_exit "et remote session: handoff failure propagates" 1 "$rc"
_assert_contains "et remote session: propagated failure stays actionable" \
  "failed to seed ET handoff state on server1" "$result"

# Each one-shot command must reach the peer now, even if an ET login never
# follows. Let the mock execute any handoff writer in a fresh state directory.
_assert_ssh_management() {
  local label="$1" expected="$2" state log
  shift 2
  state=$(_tmpdir)
  _run_herdr_ds MOCK_SSH_HANDOFF_STATE="$state" DS_SHELL_NAME=bash "$ds_cli" "$@"
  log=$(cat "$REMOTE_LOG")
  _assert_exit "$label: dispatch succeeds" 0 "$herdr_rc"
  _assert_contains "$label: direct SSH login command" \
    "SSH_ARGS=$(_ssh_tty_flag "$@") -- server1 NO_MUX=1 NO_TMUX=1 DS_SHELL_NAME=bash bash -lc" "$log"
  # shellcheck disable=SC2016 # The mock records the %q-encoded remote command.
  _assert_contains "$label: runs the requested peer command" 'exec\ \"\$remote_ds\"\ '"$expected" "$log"
  _assert_file_missing "$label: no handoff" "$state/attach-next"
  _assert_not_contains "$label: no ET connection" 'ET_ARGS=' "$log"
}

_assert_ssh_management 'et list' '-l' -c et -l server1
_assert_ssh_management 'et kill by address' '-k\ :dev-work' -c et -k server1:dev-work
_assert_ssh_management 'et kill literal' '-k\ --target\ dev\\\ work\\\*' -c et -k --target 'dev work*' server1
_assert_ssh_management 'et killall' '--killall' -c et --killall server1
_assert_ssh_management 'et detached share' ':dev\ --share-via\ upterm\ --no-attach' \
  -c et server1:dev --share-via upterm --no-attach
_assert_ssh_management 'et Herdr list' '--mux\ herdr\ -l' -c et --mux herdr -l server1
_assert_ssh_management 'ssh list' '-l' -c ssh -l server1
_assert_ssh_management 'autossh kill' '-k\ :dev' -c autossh -k server1:dev

_run_herdr_ds MOCK_SSH_FAIL=1 "$ds_cli" -c et --killall server1
_assert_exit "et killall: preserves SSH failure" 42 "$herdr_rc"

_run_herdr_ds "$ds_cli" -c et server1 --target $'dev\nwork'
_assert_exit "et attach: rejects newline-delimited target" 2 "$herdr_rc"
_assert_contains "et attach: explains newline rejection" \
  "ET handoff arguments cannot contain newlines" "$herdr_output"

et_state=$(_tmpdir)
_run_herdr_ds DOTFILES_MUX=herdr MOCK_SSH_HANDOFF_STATE="$et_state" "$ds_cli" -c et server1:dev \
  --share-via upterm -L 3011:3012 -R 4011:4012
_assert_exit "et attach: dispatch succeeds" 0 "$herdr_rc"
_assert_file_content "et attach: seeds the session and share arguments" \
  $':dev\n--share-via\nupterm' "$et_state/attach-next"
_assert_eq "et attach: preserves both forwards and the host" \
  $'ET_ARG=--tunnel\nET_ARG=3011:3012\nET_ARG=--reversetunnel\nET_ARG=4011:4012\nET_ARG=server1' \
  "$(grep '^ET_ARG=' "$REMOTE_LOG")"
rm -f "$MOCK_BIN/herdr"

# Test autossh connection method
result=$(_run_remote "HOST=fileserver ACTION=session SESSION=ds \
    CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "autossh remote: uses autossh" "AUTOSSH_ARGS=" "$remote_log"

# Test local-only host (connect = "-")
result=$(_run_remote "HOST=desktop ACTION=session SESSION=ds \
    CONNECT_OVERRIDE=")
_assert_contains "local-only host: error" "local-only" "$result"

# Test list action on remote
result=$(_run_remote "HOST=server1 ACTION=list CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
# shellcheck disable=SC2016 # The assertion checks remote-shell source text.
_assert_contains "remote list: passes -l" 'exec\ \"\$remote_ds\"\ -l\ ' "$remote_log"

# Test kill action on remote
result=$(_run_remote "HOST=server1 ACTION=kill SESSION=dev-myproject \
    CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "remote kill: passes -k" "-k" "$remote_log"
_assert_contains "remote kill: passes target" "dev-myproject" "$remote_log"

# Test killall action on remote
result=$(_run_remote "HOST=server1 ACTION=killall CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "remote killall: passes --killall" "--killall" "$remote_log"

# A name with a dash reaches the remote unchanged
result=$(_run_remote "HOST=server1 ACTION=session SESSION=dev-work \
    CONNECT_OVERRIDE=")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "remote dashed name: passes session name" "dev-work" "$remote_log"

# Test share backend/no-attach passed to remote
result=$(_run_remote "HOST=server1 ACTION=session SESSION=dev \
    CONNECT_OVERRIDE= DS_SHARE_VIA=upterm DS_NO_ATTACH=1")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "remote share backend: passes --share-via" "--share-via" "$remote_log"
_assert_contains "remote share backend: passes upterm" "upterm" "$remote_log"
_assert_contains "remote share backend: passes --no-attach" "--no-attach" "$remote_log"

# --share/--unshare with a remote host are refused before any connection. _remote has
# no share mapping, so a pass-through would run a bare remote ds that attaches
# to the default session. The ET case also proves no connect plugin ran: it
# would seed its handoff over ssh and then run et, both of which log.
for _share_cli in "--share server1:dev" "--unshare server1:dev" \
  "--share server1" "--share server1:dev -c et" \
  "--share server1:dev --share-via upterm"; do
  : >"$REMOTE_LOG"
  set +e
  # shellcheck disable=SC2086 # Each case is a word-split argument list.
  result=$(HOME="$TEST_HOME" DS_LIB_DIR="$CONF_DIR" DS_STATE_DIR="$DS_STATE_DIR" \
    DS_SOURCED='' "$SCRIPT_DIR/../bin/ds" $_share_cli 2>&1)
  rc=$?
  set -e
  _assert_exit "ds $_share_cli: refused" 1 "$rc"
  _assert_contains "ds $_share_cli: says local only" "is local only" "$result"
  _assert_eq "ds $_share_cli: never connects" "" "$(cat "$REMOTE_LOG")"
  if [[ "$_share_cli" == --unshare* ]]; then
    # --share-via starts a share; it cannot stop one, so don't suggest it.
    _assert_not_contains "ds $_share_cli: no share-via hint" "--share-via" \
      "$result"
  fi
done
unset _share_cli

# The supported remote form still reaches _remote through the CLI.
: >"$REMOTE_LOG"
set +e
result=$(HOME="$TEST_HOME" DS_LIB_DIR="$CONF_DIR" DS_STATE_DIR="$DS_STATE_DIR" \
  DS_SOURCED='' "$SCRIPT_DIR/../bin/ds" server1:dev --share-via upterm 2>&1)
rc=$?
set -e
_assert_exit "ds server1:dev --share-via upterm: dispatches" 0 "$rc"
remote_log=$(cat "$REMOTE_LOG")
_assert_contains "ds server1:dev --share-via upterm: connects" \
  "SSH_HOST=server1" "$remote_log"
# The SSH mock records the %q-encoded remote command.
_assert_contains "ds server1:dev --share-via upterm: passes backend" \
  ':dev\ --share-via\ upterm' "$remote_log"

# Array env-for-command (VAR=(a b) cmd) only works single-element in bash,
# so split assignments with `;` for the FORWARDS / R_FORWARDS array setup.

# Test -L port forwarding through ssh transport (3-part form)
result=$(_run_remote "HOST=server1 ACTION=session SESSION=ds \
    CONNECT_OVERRIDE=; FORWARDS=(3011:3011);")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "ssh forward: passes -L" "-L" "$remote_log"
_assert_contains "ssh forward: passes 3-part spec" "3011:localhost:3011" "$remote_log"

# Test multiple -L forwards through ssh transport
result=$(_run_remote "HOST=server1 ACTION=session SESSION=ds \
    CONNECT_OVERRIDE=; FORWARDS=(3011:3011 8080:80);")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "ssh forward: first spec" "3011:localhost:3011" "$remote_log"
_assert_contains "ssh forward: second spec" "8080:localhost:80" "$remote_log"

# Test -L port forwarding through autossh transport
result=$(_run_remote "HOST=fileserver ACTION=session SESSION=ds \
    CONNECT_OVERRIDE=; FORWARDS=(3011:3011);")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "autossh forward: passes -L" "-L" "$remote_log"
_assert_contains "autossh forward: passes 3-part spec" "3011:localhost:3011" "$remote_log"

# Test -R reverse forwarding through ssh transport. Spec is REMOTE:LOCAL
# (ssh's -R shorthand: bind on server : target on client). ssh gets the
# 3-part form REMOTE:localhost:LOCAL, passed through directly.
result=$(_run_remote "HOST=server1 ACTION=session SESSION=ds \
    CONNECT_OVERRIDE=; R_FORWARDS=(3333:2222);")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "ssh reverse: passes -R" "-R" "$remote_log"
_assert_contains "ssh reverse: 3-part spec direct" "3333:localhost:2222" "$remote_log"

# Test combined -L and -R through ssh transport
result=$(_run_remote "HOST=server1 ACTION=session SESSION=ds \
    CONNECT_OVERRIDE=; FORWARDS=(3011:3011); R_FORWARDS=(3333:2222);")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "ssh combined: has -L spec" "3011:localhost:3011" "$remote_log"
_assert_contains "ssh combined: has -R spec" "3333:localhost:2222" "$remote_log"

# Test -R reverse forwarding through autossh transport
result=$(_run_remote "HOST=fileserver ACTION=session SESSION=ds \
    CONNECT_OVERRIDE=; R_FORWARDS=(3333:2222);")
remote_log=$(cat "$REMOTE_LOG" 2>/dev/null || true)
_assert_contains "autossh reverse: passes -R" "-R" "$remote_log"
_assert_contains "autossh reverse: 3-part spec direct" "3333:localhost:2222" "$remote_log"

# Interactive SSH sessions need the same parent relay as an interactive
# shell's `ssh` function; non-attaching commands retain their plain transport.
result=$(_run_remote "HOST=server1 ACTION=session SESSION='dev work*' \
    CONNECT_OVERRIDE= DS_SHELL_NAME=zsh; FORWARDS=(3011:3012); R_FORWARDS=(4011:4012);")
termnav_log=$(cat "$TERMNAV_LOG")
remote_log=$(cat "$REMOTE_LOG")
_assert_contains "ssh navigation: selects provider SSH entrypoint" $'ssh\n-t\n-L\n3011:localhost:3012\n-R\n4011:localhost:4012\n--\nserver1\n' "$termnav_log"
_assert_contains "ssh navigation: preserves SSH argument boundaries" \
  $'SSH_ARG=-L\nSSH_ARG=3011:localhost:3012\nSSH_ARG=-R\nSSH_ARG=4011:localhost:4012\nSSH_ARG=--\nSSH_ARG=server1\nSSH_ARG=if command -v zsh' "$remote_log"
_assert_contains "ssh navigation: preserves remote auto-attach opt-out" \
  'NO_TMUX=1 DS_SHELL_NAME=zsh' "$remote_log"
_assert_contains "ssh navigation: sends both opt-out names to the peer" \
  'NO_MUX=1 NO_TMUX=1 DS_SHELL_NAME=zsh' "$remote_log"
_assert_contains "ssh navigation: preserves spaced session payload" \
  'dev\\\ work\\\*' "$remote_log"

for management_action in list kill killall; do
  result=$(_run_remote "HOST=server1 ACTION=$management_action SESSION=dev CONNECT_OVERRIDE=")
  _assert_eq "ssh navigation: $management_action bypasses provider" "" "$(cat "$TERMNAV_LOG")"
  _assert_contains "ssh navigation: $management_action retains SSH" \
    'SSH_HOST=server1' "$(cat "$REMOTE_LOG")"
done
result=$(_run_remote "HOST=server1 ACTION=session SESSION=dev CONNECT_OVERRIDE= DS_NO_ATTACH=1")
_assert_eq "ssh navigation: no-attach bypasses provider" "" "$(cat "$TERMNAV_LOG")"
_assert_contains "ssh navigation: no-attach retains remote flag" \
  '--no-attach' "$(cat "$REMOTE_LOG")"

# Installing Termnav must not change another connect method's ownership.
for connect_method in autossh et; do
  result=$(_run_remote "HOST=server1 ACTION=session SESSION=dev CONNECT_OVERRIDE=$connect_method")
  _assert_eq "ssh navigation: $connect_method bypasses provider" "" "$(cat "$TERMNAV_LOG")"
done

# Put only Bash and the mock SSH command on PATH when dispatching. A system
# Termnav must not satisfy the optional provider lookup in this negative case.
remote_fallback_bin=$(_tmpdir)
ln -s "$BASH" "$remote_fallback_bin/bash"
ln -s "$MOCK_BIN/ssh" "$remote_fallback_bin/ssh"
printf -v remote_fallback_path '%q' "$remote_fallback_bin"
result=$(_run_remote \
  "PATH=$remote_fallback_path HOST=server1 ACTION=session SESSION=dev CONNECT_OVERRIDE=")
_assert_contains "ssh navigation: absent provider falls back to SSH" \
  'SSH_HOST=server1' "$(cat "$REMOTE_LOG")"
_assert_eq "ssh navigation: fallback does not invoke provider" "" "$(cat "$TERMNAV_LOG")"

# Once a provider starts, never retry authentication through a second SSH
# connection. Propagate its failure and preserve stdin for the launched peer.
: >"$REMOTE_LOG"
set +e
MOCK_TERMNAV_FAIL=1 \
  bash -c 'export DS_SOURCED=1; . "$1"; HOST=server1 ACTION=session SESSION=dev CONNECT_OVERRIDE= _remote' _ "$SCRIPT_DIR/../bin/ds"
rc=$?
set -e
_assert_exit "ssh navigation: provider failure propagates" 43 "$rc"
_assert_eq "ssh navigation: failed provider never retries SSH" "" "$(cat "$REMOTE_LOG")"

: >"$REMOTE_LOG"
set +e
printf '%s\n' queued-command | MOCK_SSH_FAIL=1 \
  bash -c 'export DS_SOURCED=1; . "$1"; HOST=server1 ACTION=session SESSION=dev CONNECT_OVERRIDE= _remote' _ "$SCRIPT_DIR/../bin/ds"
rc=$?
set -e
_assert_exit "ssh navigation: SSH failure propagates through provider" 42 "$rc"

printf '%s\n' queued-command | MOCK_SSH_READ_STDIN=1 \
  bash -c 'export DS_SOURCED=1; . "$1"; HOST=server1 ACTION=session SESSION=dev CONNECT_OVERRIDE= _remote' _ "$SCRIPT_DIR/../bin/ds"
_assert_contains "ssh navigation: stdin reaches SSH unchanged" \
  'SSH_STDIN[0]=queued-command' "$(cat "$REMOTE_LOG")"

# ---------------------------------------------------------------------------
# Tests: Connect config comments and blank lines
# ---------------------------------------------------------------------------

echo ""
echo "=== Edge cases ==="

cat >"$CONF_DIR/connect.conf" <<'EOF'
# This is a comment

  # Indented comment
host1       ssh

host2       et
EOF

_reset_lookup
lookup_host "host1"
_assert_eq "host1 found (blank lines ignored)" "ssh" "$CONNECT"

_reset_lookup
lookup_host "host2"
_assert_eq "host2 found (blank lines ignored)" "et" "$CONNECT"
