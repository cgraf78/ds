# shellcheck shell=bash
# shellcheck disable=SC2317
: "${_ds_test_dir:?Run bash tests/ds-test}"
: "${_resurrect_guard:?Set by sessions.sh}"

# ---------------------------------------------------------------------------
# Tests: CLI robustness (unterminated config lines, session names, dup args)
# ---------------------------------------------------------------------------

echo ""
echo "=== CLI robustness ==="

# A final config line without trailing newline must load, not silently drop.
printf 'nlhost1 ssh\nnlhost2 autossh' >"$CONF_DIR/connect-nonl.conf"
if lookup_host nlhost2; then
  _pass "nonl: lookup_host finds host on unterminated last line"
else
  _fail "nonl: lookup_host finds host on unterminated last line"
fi
_assert_eq "nonl: lookup_host returns last-line connect method" "autossh" "$CONNECT"
if lookup_host nlhost1; then
  _pass "nonl: lookup_host still finds host on terminated line"
else
  _fail "nonl: lookup_host still finds host on terminated line"
fi
rm -f "$CONF_DIR/connect-nonl.conf"

# The generated shell completions parse the same config files, so their loop
# must carry the unterminated-line guard.
_nonl_bash_init=$(_do_init bash)
_nonl_bash_guards=$(printf '%s\n' "$_nonl_bash_init" | grep -c -F '|| [[ -n ' || true)
_assert_eq "nonl: bash completion guards its config loop" "1" "$_nonl_bash_guards"
_nonl_zsh_init=$(_do_init zsh)
_nonl_zsh_guards=$(printf '%s\n' "$_nonl_zsh_init" | grep -c -F '|| [[ -n ' || true)
_assert_eq "nonl: zsh completion guards its config loop" "1" "$_nonl_zsh_guards"

# Session names outside [A-Za-z0-9_-] are rejected at parse time: tmux would
# rewrite them at creation, leaving a session ds can never re-find.
_robust_rc=0
_robust_out=$(HOME="$TEST_HOME" TMUX="" DS_SOURCED="" "$SCRIPT_DIR/../bin/ds" ':a:b' --no-attach 2>&1) || _robust_rc=$?
_assert_exit "session names: colon rejected" 1 "$_robust_rc"
_assert_contains "session names: colon error is actionable" "invalid session name 'a:b'" "$_robust_out"
_robust_rc=0
_robust_out=$(HOME="$TEST_HOME" TMUX="" DS_SOURCED="" "$SCRIPT_DIR/../bin/ds" ':c.d' --no-attach 2>&1) || _robust_rc=$?
_assert_exit "session names: dot rejected" 1 "$_robust_rc"
_assert_contains "session names: dot error is actionable" "invalid session name 'c.d'" "$_robust_out"
_robust_rc=0
_robust_out=$(HOME="$TEST_HOME" TMUX="" DS_SOURCED="" "$SCRIPT_DIR/../bin/ds" ':with space' --no-attach 2>&1) || _robust_rc=$?
_assert_exit "session names: space rejected" 1 "$_robust_rc"
_robust_rc=0
_robust_out=$(HOME="$TEST_HOME" TMUX="" DS_SOURCED="" MOCK_SESSIONS="" "$SCRIPT_DIR/../bin/ds" :valid-name_1 --no-attach 2>&1) || _robust_rc=$?
_assert_exit "session names: valid name accepted" 0 "$_robust_rc"

# A failed tmux new-session must fail ds instead of configuring a phantom.
_reset_tmux_log
_robust_rc=0
_robust_out=$(HOME="$TEST_HOME" TMUX="" DS_SOURCED="" MOCK_TMUX_NEW_SESSION_FAIL=1 MOCK_SESSIONS="" "$SCRIPT_DIR/../bin/ds" :fresh --no-attach 2>&1) || _robust_rc=$?
_assert_exit "new-session failure: ds exits nonzero" 1 "$_robust_rc"
_assert_contains "new-session failure: creation was attempted" "new-session -d -s fresh" "$(_tmux_log)"
_assert_not_contains "new-session failure: no setup after failed create" "set-environment" "$(_tmux_log)"

# A lost create race adopts the winner by ID so logins survive, but only
# the process that successfully created the session may initialize it.
_reset_tmux_log
_race_winner_file="$(_tmpdir)/race-winner"
rm -f "$_race_winner_file"
_robust_rc=0
_robust_out=$(HOME="$TEST_HOME" TMUX="" DS_SOURCED="" MOCK_TMUX_NEW_SESSION_FAIL=1 MOCK_TMUX_RACE_WINNER_FILE="$_race_winner_file" MOCK_SESSIONS="" "$SCRIPT_DIR/../bin/ds" :chat-racesesh 2>&1) || _robust_rc=$?
_assert_exit "create race: ds exits zero" 0 "$_robust_rc"
_race_log=$(_tmux_log)
_assert_contains "create race: creation was attempted" "new-session -d -s chat-racesesh" "$_race_log"
_assert_contains "create race: ds attaches to winner's ID" "attach-session -t '\$1'" "$_race_log"
_assert_eq "create race: winner is not set up or marked managed" "" \
  "$(grep -E '^tmux (new-window|set-|rename-|split-window|send-keys)' <<<"$_race_log" || true)"
_assert_not_contains "create race: duplicate noise stays silent" "new-session failed" "$_robust_out"

# Repeated session/host args are a mistake, not last-wins.
_robust_rc=0
_robust_out=$(HOME="$TEST_HOME" TMUX="" DS_SOURCED="" "$SCRIPT_DIR/../bin/ds" :prod :db --no-attach 2>&1) || _robust_rc=$?
_assert_exit "dup args: two session names rejected" 1 "$_robust_rc"
_assert_contains "dup args: session error message" "only one address allowed" "$_robust_out"
_robust_rc=0
_robust_out=$(HOME="$TEST_HOME" TMUX="" DS_SOURCED="" "$SCRIPT_DIR/../bin/ds" a b 2>&1) || _robust_rc=$?
_assert_exit "dup args: two hosts rejected" 1 "$_robust_rc"
_assert_contains "dup args: host error message" "only one address allowed" "$_robust_out"
_robust_rc=0
_robust_out=$(HOME="$TEST_HOME" TMUX="" DS_SOURCED="" "$SCRIPT_DIR/../bin/ds" @b 2>&1) || _robust_rc=$?
_assert_exit "legacy @host address is rejected" 1 "$_robust_rc"
_assert_contains "legacy @host rejection is actionable" "without a leading @" "$_robust_out"
: >"$REMOTE_LOG"
_robust_rc=0
_robust_out=$(HOME="$TEST_HOME" TMUX="" DS_SOURCED="" "$SCRIPT_DIR/../bin/ds" definitely-not-configured-xyz:dev 2>&1) || _robust_rc=$?
_assert_exit "dup args: single session plus host accepted" 0 "$_robust_rc"
_assert_contains "dup args: single host dispatched" "SSH_HOST=definitely-not-configured-xyz" "$(cat "$REMOTE_LOG")"

# Resurrect failures name the snapshot path instead of exiting silent.
_robust_missing=$(_tmpdir)/no-such-snapshot
_robust_rc=0
_robust_out=$(_do_resurrect_save "$_robust_missing" 2>&1) || _robust_rc=$?
_assert_exit "resurrect: save to missing file fails" 1 "$_robust_rc"
_assert_contains "resurrect: save names the missing path" "$_robust_missing" "$_robust_out"
_robust_rc=0
_robust_out=$(_do_resurrect_restore "$_robust_missing" 2>&1) || _robust_rc=$?
_assert_exit "resurrect: restore of missing file fails" 1 "$_robust_rc"
_assert_contains "resurrect: restore names the missing path" "$_robust_missing" "$_robust_out"
rm -f "$(_resurrect_dir)/last"
_robust_rc=0
_robust_out=$(_do_resurrect_restore "" 2>&1) || _robust_rc=$?
_assert_exit "resurrect: restore with no last file fails" 1 "$_robust_rc"
_assert_contains "resurrect: restore names the default path" "last" "$_robust_out"
_robust_real=$(_tmpdir)/real.txt
printf 'x\n' >"$_robust_real"
_robust_link=$(_tmpdir)/link.txt
ln -s "$_robust_real" "$_robust_link"
_robust_rc=0
_robust_out=$(_do_resurrect_save "$_robust_link" 2>&1) || _robust_rc=$?
_assert_exit "resurrect: save through symlink fails" 1 "$_robust_rc"
_assert_contains "resurrect: save names the symlink path" "$_robust_link" "$_robust_out"
# shellcheck disable=SC2329  # _do_resurrect_save invokes this chmod shadow indirectly.
chmod() { return 1; }
_robust_rc=0
_robust_out=$(_do_resurrect_save "$_robust_real" 2>&1) || _robust_rc=$?
_assert_exit "resurrect: save with chmod failure fails" 1 "$_robust_rc"
_assert_contains "resurrect: save names the unsecurable path" "$_robust_real" "$_robust_out"
unset -f chmod

# Live tmux proves the rejection happens before any server contact, and that a
# valid name still creates an exactly-findable session. Isolated socket, no
# user config, server killed afterwards.
if [[ -n "$REAL_TMUX" ]]; then
  _test_tmux_socket "$REAL_TMUX" robust
  _robust_sock=$TEST_TMUX_SOCKET
  _robust_bin=$(_tmpdir)
  # shellcheck disable=SC2016  # intentional — the shim needs a literal $@
  cat >"$_robust_bin/tmux" <<EOF
#!/usr/bin/env bash
exec "$REAL_TMUX" -S "$_robust_sock" -f /dev/null "\$@"
EOF
  chmod +x "$_robust_bin/tmux"
  _robust_rc=0
  _robust_out=$(PATH="$_robust_bin:$PATH" HOME="$TEST_HOME" TMUX="" TMUX_PANE="" DS_SOURCED="" "$SCRIPT_DIR/../bin/ds" ':rej:ected' --no-attach 2>&1) || _robust_rc=$?
  _assert_exit "tmux: colon name rejected" 1 "$_robust_rc"
  _assert_contains "tmux: rejection message" "invalid session name" "$_robust_out"
  if "$REAL_TMUX" -S "$_robust_sock" -f /dev/null ls >/dev/null 2>&1; then
    _fail "tmux: rejected name starts no server"
  else
    _pass "tmux: rejected name starts no server"
  fi
  _robust_rc=0
  PATH="$_robust_bin:$PATH" HOME="$TEST_HOME" TMUX="" TMUX_PANE="" DS_SOURCED="" "$SCRIPT_DIR/../bin/ds" :oksession --no-attach >/dev/null 2>&1 || _robust_rc=$?
  _assert_exit "tmux: valid name creates session" 0 "$_robust_rc"
  if "$REAL_TMUX" -S "$_robust_sock" -f /dev/null has-session -t '=oksession' >/dev/null 2>&1; then
    _pass "tmux: created session is exactly findable"
  else
    _fail "tmux: created session is exactly findable"
  fi
  _stop_test_tmux "$_robust_sock"
fi

# ---------------------------------------------------------------------------
# Tests: Hot-path characterization (behavior pins for latency work)
# ---------------------------------------------------------------------------
# These pin externally visible behavior (outputs, exit codes, ordering) so
# hot-path optimizations cannot accidentally change it.

echo ""
echo "=== Hot-path characterization ==="

unset MOCK_TMUX_SESSION_ROWS MOCK_DS_OPTION_MANAGED MOCK_SESSIONS
export MOCK_DS_SHELL_NAME="bash"

# _do_list: exact output, ordering, exit code.
export MOCK_TMUX_LS=$'alpha\nbeta\ngamma'
export MOCK_DS_MANAGED=" alpha gamma"
set +e
_char_list_out=$(_do_list)
_char_list_rc=$?
set -e
_assert_exit "char: list exit code" 0 "$_char_list_rc"
_assert_eq "char: list exact output and order" \
  $'alpha: 3 windows (detached)\nbeta: 3 windows (detached)\ngamma: 3 windows (detached)' "$_char_list_out"
export MOCK_TMUX_LS="zzz-unmanaged"
export MOCK_DS_MANAGED=""
_assert_eq "char: list native-only output" "zzz-unmanaged: 3 windows (detached)" "$(_do_list)"
export MOCK_TMUX_LS=""
_assert_eq "char: list empty message" "(no active tmux sessions)" "$(_do_list)"

# _do_killall: exact kill set, order, messages, exit code.
export MOCK_TMUX_LS=$'k1\nk2\nk3'
export MOCK_DS_MANAGED=" k1 k3"
_reset_tmux_log
set +e
_char_killall_out=$(_do_killall)
_char_killall_rc=$?
set -e
_assert_exit "char: killall exit code" 0 "$_char_killall_rc"
_assert_eq "char: killall messages in order" $'killed k1\nkilled k3' "$_char_killall_out"
_char_killall_log=$(_tmux_log)
_assert_contains "char: killall kills k1" "kill-session -t '\$1'" "$_char_killall_log"
_assert_not_contains "char: killall skips k2" "kill-session -t '\$2'" "$_char_killall_log"
_assert_contains "char: killall kills k3" "kill-session -t '\$3'" "$_char_killall_log"
export MOCK_TMUX_LS=""
export MOCK_DS_MANAGED=""
_assert_eq "char: killall empty message" "(no active ds sessions)" "$(_do_killall)"

# Resurrect save: exact record bytes, mode, skips.
_char_save_file=$(_tmpdir)/char-save.txt
printf 'pane\ts1\t1\n' >"$_char_save_file"
export MOCK_SESSIONS="s1 s2 s3"
export MOCK_DS_MANAGED=" s1 s2"
export MOCK_DS_SHELL_NAME="zsh"
set +e
_do_resurrect_save "$_char_save_file"
_char_save_rc=$?
set -e
_assert_exit "char: save exit code" 0 "$_char_save_rc"
_assert_eq "char: save exact records" \
  $'pane\ts1\t1\nds-v1\ts1\tzsh\nds-v1\ts2\tzsh' "$(cat "$_char_save_file")"
export MOCK_DS_SHELL_NAME="not a shell"
printf 'pane\ts1\t1\n' >"$_char_save_file"
_do_resurrect_save "$_char_save_file"
_assert_eq "char: save skips invalid shells" \
  $'pane\ts1\t1' "$(cat "$_char_save_file")"
export MOCK_DS_SHELL_NAME="bash"

# Resurrect restore: skips unknown sessions and malformed lines, exit code.
printf 'ds-v1\tghost\tbash\nNOT-A-RECORD\nds-v1\tbad\thas\textra\n' >"$_char_save_file"
export MOCK_SESSIONS="real"
export MOCK_DS_MANAGED=""
_reset_tmux_log
set +e
_do_resurrect_restore "$_char_save_file"
_char_restore_rc=$?
set -e
_assert_exit "char: restore exit code" 0 "$_char_restore_rc"
_assert_not_contains "char: restore skips unknown session" \
  "DS_MANAGED" "$(_tmux_log)"
_assert_contains "char: restore still marks server restore complete" \
  "$_resurrect_guard set-option -g @ds_resurrect_restored_at 1234567890" "$(_tmux_log)"

# _shell_name: output pins (DS_SHELL_NAME wins; SHELL basename; default).
_assert_eq "char: shell-name honors DS_SHELL_NAME" "zsh" "$(DS_SHELL_NAME=zsh _shell_name)"
_char_no_ps_bin=$(_tmpdir)/char-no-ps
mkdir -p "$_char_no_ps_bin"
_assert_eq "char: shell-name falls back to SHELL basename" "fish" \
  "$(PATH="$_char_no_ps_bin" SHELL=/usr/bin/fish _shell_name)"
_assert_eq "char: shell-name defaults to bash" \
  "$(PATH="$_char_no_ps_bin" SHELL='' _shell_name)" "bash"

# A program that is not a shell can start ds. Taking its name for a shell ran
# `timeout -lc ...` on the remote host and made it a new session's login shell.
# A link to Bash gives ps any parent name on every platform.
_char_parent_bin=$(_tmpdir)/char-parents
mkdir -p "$_char_parent_bin"
for _char_parent in runner zsh customsh; do
  ln -s "$BASH" "$_char_parent_bin/$_char_parent"
done

# Print the remote command that ds sends when PARENT starts it.
_remote_command_from() {
  local parent="$1" login="$2"
  : >"$REMOTE_LOG"
  # The trailing status keeps Bash from replacing itself with ds.
  # shellcheck disable=SC2016 # The parent expands these.
  env -u DS_SHELL_NAME -u DS_SOURCED SHELL="$login" PATH="$_char_parent_bin:$PATH" \
    "$parent" -c '"$1" -l server1; exit $?' parent "$SCRIPT_DIR/../bin/ds" >/dev/null 2>&1 ||
    printf 'ds failed\n'
  cat "$REMOTE_LOG"
}

_char_remote=$(_remote_command_from runner /bin/zsh)
_assert_contains "shell-name: a non-shell parent uses the login shell remotely" \
  "DS_SHELL_NAME=zsh zsh -lc" "$_char_remote"
_assert_not_contains "shell-name: a non-shell parent is not sent to the host" \
  "runner" "$_char_remote"
_assert_contains "shell-name: a non-shell parent without SHELL uses bash" \
  "server1 NO_MUX=1 NO_TMUX=1 DS_SHELL_NAME=bash bash -lc" "$(_remote_command_from runner '')"
_assert_contains "shell-name: a parent shell wins over the login shell" \
  "DS_SHELL_NAME=zsh zsh -lc" "$(_remote_command_from zsh /bin/bash)"
_assert_contains "shell-name: a parent that is the login shell counts as a shell" \
  "DS_SHELL_NAME=customsh customsh -lc" "$(_remote_command_from customsh /opt/bin/customsh)"
if [[ -n "$REAL_PYTHON3" ]]; then
  : >"$REMOTE_LOG"
  env -u DS_SHELL_NAME -u DS_SOURCED SHELL=/bin/bash "$REAL_PYTHON3" -c \
    'import subprocess, sys; sys.exit(subprocess.run([sys.argv[1], "-l", "server1"]).returncode)' \
    "$SCRIPT_DIR/../bin/ds" >/dev/null 2>&1 || true
  _assert_contains "shell-name: Python starts a remote list through bash" \
    "server1 NO_MUX=1 NO_TMUX=1 DS_SHELL_NAME=bash bash -lc" "$(cat "$REMOTE_LOG")"
fi
# The same name becomes the login shell of a session created here.
# shellcheck disable=SC2016 # The child expands these.
_assert_eq "shell-name: a non-shell parent is not a local login shell" \
  "exec $BASH -l" "$(
    env -u DS_SHELL_NAME DS_SOURCED=1 SHELL="$BASH" BASH_REAL="$BASH" PATH="$_char_parent_bin:${BASH%/*}:$PATH" \
      runner -c '"$BASH_REAL" -c ". \"\$1\"; _shell_login_cmd" ds "$1"; exit $?' parent "$SCRIPT_DIR/../bin/ds"
  )"

# Window-option detection must work on tmux without -q (3.6 rejects the
# flag, which used to fail reconciliation and leave the marker unset).
export MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT=" custom "
set +e
_window_option_set "%9" pane-border-format
_char_f2_set_rc=$?
set -e
_assert_exit "window option detection tolerates tmux without -q (set)" 0 "$_char_f2_set_rc"
unset MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT
set +e
_window_option_set "%9" pane-border-format
_char_f2_unset_rc=$?
set -e
_assert_exit "window option detection tolerates tmux without -q (unset)" 1 "$_char_f2_unset_rc"

echo ""
echo "=== Shell-name memoization ==="

# Isolated `ps` shim: counts invocations, delegates faithfully.
_char_ps_bin=$(_tmpdir)/char-psbin
mkdir -p "$_char_ps_bin"
_char_real_ps=$(command -v ps)
_char_ps_log=$(_tmpdir)/char-ps.log
{
  printf '#!/usr/bin/env bash\n'
  printf 'printf "ps\\n" >>%q\n' "$_char_ps_log"
  printf 'exec %q "$@"\n' "$_char_real_ps"
} >"$_char_ps_bin/ps"
chmod +x "$_char_ps_bin/ps"
_char_old_path=$PATH

# Repeated direct calls share one parent lookup (same PPID, same shell).
unset _DS_SHELL_PARENT_PPID _DS_SHELL_PARENT_NAME
: >"$_char_ps_log"
export PATH="$_char_ps_bin:$PATH"
_shell_name >/dev/null
_shell_name >/dev/null
export PATH="$_char_old_path"
# Linux answers from /proc and starts no ps at all.
_char_ps_calls=1
[[ ! -r /proc/self/comm ]] || _char_ps_calls=0
_assert_eq "shell-name memoizes parent lookup across direct calls" \
  "$_char_ps_calls" "$(wc -l <"$_char_ps_log" | tr -d ' ')"

# Both ways to look up a process give the same answer.
_assert_eq "process name matches ps" "$(basename -- "$(ps -p "$$" -o comm= | sed 's/^-//')")" \
  "$(basename -- "$(_process_name "$$" | sed 's/^-//')")"
_assert_eq "parent PID matches ps" "$(ps -p "$$" -o ppid= | tr -d ' ')" "$(_parent_pid "$$")"
_assert_eq "a process that is gone has no name" "" "$(_process_name 999999999)"
: >"$_char_ps_log"
_assert_exit "an ancestor is found" 0 "$(
  # Systems without /proc need the real ps.
  # shellcheck disable=SC2030 # Only for this lookup.
  [[ "$_char_ps_calls" != 0 ]] || PATH="$_char_ps_bin:$PATH"
  _has_ancestor "$PPID" && echo 0 || echo 1
)"
_assert_eq "an ancestor is found without ps on Linux" "0" "$(wc -l <"$_char_ps_log" | tr -d ' ')"
_assert_exit "a stranger is no ancestor" 1 "$(_has_ancestor 999999999 && echo 0 || echo 1)"

# The create path resolves the parent shell once per process even though
# every call site runs in its own command substitution (subshell writes
# cannot propagate, so the answer is warmed process-wide instead).
export MOCK_SESSIONS="" MOCK_DS_MANAGED="" MOCK_DS_OPTION_MANAGED=""
: >"$_char_ps_log"
# shellcheck disable=SC2031 # The lookup above kept its PATH to itself.
export PATH="$_char_ps_bin:$PATH"
(
  unset DS_SHELL_NAME _DS_SHELL_PARENT_PPID _DS_SHELL_PARENT_NAME
  # shellcheck disable=SC2034 # Consumed dynamically by _do_session_prepare.
  SESSION="charnew" DS_SHARE_VIA=""
  _reset_tmux_log
  _do_session_prepare 0 ""
)
export PATH="$_char_old_path"
_assert_eq "create path runs ps at most once per process" \
  "$_char_ps_calls" "$(wc -l <"$_char_ps_log" | tr -d ' ')"
_assert_contains "create path still wires login shell" \
  "tmux set-option -t \$1 default-command exec " "$(_tmux_log)"

echo ""
echo "=== Managed-state options ==="

# Listing includes native and managed sessions and never probes ownership.
export MOCK_TMUX_LS=$'o1\no2\nu1'
export MOCK_DS_OPTION_MANAGED=" o1 o2"
export MOCK_DS_MANAGED=""
_reset_tmux_log
_opt_list_out=$(_do_list)
_assert_eq "option list exact output" \
  $'o1: 3 windows (detached)\no2: 3 windows (detached)\nu1: 3 windows (detached)' "$_opt_list_out"
_assert_eq "option list uses one call with native sessions" \
  "1" "$(grep -c '^tmux ' <<<"$(_tmux_log)")"
export MOCK_TMUX_LS=$'o1\no2'
_reset_tmux_log
_do_list >/dev/null
_assert_eq "option list uses one tmux call when all rows carry the marker" \
  "1" "$(grep -c '^tmux ' <<<"$(_tmux_log)")"

# Mixing legacy managed sessions into the inventory also requires no probes.
export MOCK_TMUX_LS=$'o1\nl1\nu1'
export MOCK_DS_OPTION_MANAGED=" o1"
export MOCK_DS_MANAGED=" l1"
_reset_tmux_log
_opt_mixed_out=$(_do_list)
_assert_eq "mixed list exact output" \
  $'o1: 3 windows (detached)\nl1: 3 windows (detached)\nu1: 3 windows (detached)' "$_opt_mixed_out"
_assert_eq "mixed list uses one call with legacy sessions" \
  "1" "$(grep -c '^tmux ' <<<"$(_tmux_log)")"

# Single-session managed check: option first, env fallback.
export MOCK_DS_OPTION_MANAGED=" osess"
export MOCK_DS_MANAGED=" lsess"
if _session_is_managed osess; then
  _pass "single-session check honors option"
else
  _fail "single-session check honors option"
fi
if _session_is_managed lsess; then
  _pass "single-session check falls back to env"
else
  _fail "single-session check falls back to env"
fi
if _session_is_managed plain; then
  _fail "single-session check rejects unmanaged"
else
  _pass "single-session check rejects unmanaged"
fi
_reset_tmux_log
# Guarded: under `set -e` a bare failing call aborts the suite instead of
# reporting FAIL; the log-count asserts below are the discriminators.
_session_is_managed osess || true
_assert_eq "option check uses one call" \
  "1" "$(grep -c '^tmux ' <<<"$(_tmux_log)")"
_reset_tmux_log
_session_is_managed lsess || true
_assert_eq "legacy check probes option then env" \
  "2" "$(grep -c '^tmux ' <<<"$(_tmux_log)")"

# Shell lookup: option value first, env fallback, validated both ways.
export MOCK_DS_OPTION_MANAGED=" osess"
# Uncoupled: osess is option-managed but not env-managed, so only the
# option can answer and this test discriminates the option path.
export MOCK_DS_MANAGED=" lsess"
export MOCK_DS_SHELL_NAME="zsh"
_assert_eq "shell lookup reads option" "zsh" "$(_session_shell_name osess)"
_assert_eq "shell lookup falls back to env" "zsh" "$(_session_shell_name lsess)"
export MOCK_DS_SHELL_NAME="not a shell"
if _session_shell_name osess >/dev/null; then
  _fail "shell lookup rejects invalid option value"
else
  _pass "shell lookup rejects invalid option value"
fi
export MOCK_DS_SHELL_NAME="bash"

# Reconcile publishes the option markers alongside env.
_reset_tmux_log
# Guarded: see the note above — a regression must FAIL, not abort the run.
_reconcile_ds_session rsess "\$9" bash || true
_opt_reconcile_log=$(_tmux_log)
_assert_contains "reconcile publishes @ds_managed" \
  "tmux set-option -t rsess @ds_managed 1" "$_opt_reconcile_log"
_assert_contains "reconcile publishes @ds_shell" \
  "tmux set-option -t rsess @ds_shell bash" "$_opt_reconcile_log"
_assert_contains "reconcile keeps env markers" \
  "tmux set-environment -t rsess DS_MANAGED 1" "$_opt_reconcile_log"

# Killall probes for a local marker by ID, never a global option. Option-marked
# sessions need no env fallback and only owned sessions are passed to the guard.
export MOCK_TMUX_LS=$'k1\nk2\nk3'
export MOCK_DS_OPTION_MANAGED=" k1 k3"
export MOCK_DS_MANAGED=""
_reset_tmux_log
_opt_killall_out=$(_do_killall)
_assert_eq "option killall messages" $'killed k1\nkilled k3' "$_opt_killall_out"
_opt_killall_log=$(_tmux_log)
_assert_eq "option killall probes local options by session ID" \
  $'tmux show-options -t $1 -qv @ds_managed\ntmux show-options -t $2 -qv @ds_managed\ntmux show-options -t $3 -qv @ds_managed' \
  "$(grep '^tmux show-options ' <<<"$_opt_killall_log")"
_assert_eq "option killall uses env fallback only without a local option" \
  "tmux show-environment -t \$2 DS_MANAGED" "$(grep '^tmux show-environment ' <<<"$_opt_killall_log")"

# Save takes one inventory, then reads local options and checks each lifetime.
_opt_save_file=$(_tmpdir)/opt-save.txt
printf 'pane\ts1\t1\n' >"$_opt_save_file"
unset MOCK_TMUX_LS
export MOCK_SESSIONS="s1 s2 s3"
export MOCK_DS_OPTION_MANAGED=" s1 s2 s3"
export MOCK_DS_MANAGED=""
export MOCK_DS_SHELL_NAME="zsh"
_reset_tmux_log
_do_resurrect_save "$_opt_save_file"
_assert_eq "option save exact records" \
  $'pane\ts1\t1\nds-v1\ts1\tzsh\nds-v1\ts2\tzsh\nds-v1\ts3\tzsh' "$(cat "$_opt_save_file")"
_opt_save_log=$(_tmux_log)
_assert_eq "option save takes one inventory" \
  "1" "$(grep -c '^tmux -u list-sessions -F ' <<<"$_opt_save_log")"
_assert_eq "option save reads local ownership and shell by session ID" \
  "6" "$(grep -c '^tmux show-options -t \$[123] -qv @ds_' <<<"$_opt_save_log")"
_assert_eq "option save rechecks the selected session IDs" \
  "3" "$(grep -c '^tmux -u display-message -p -t \$[123] ' <<<"$_opt_save_log")"
_assert_not_contains "option save does not need legacy env probes" "show-environment" "$_opt_save_log"

# Mixed save falls back to env only when local options do not answer.
printf 'pane\ts1\t1\n' >"$_opt_save_file"
export MOCK_DS_OPTION_MANAGED=" s1"
export MOCK_DS_MANAGED=" s2"
_reset_tmux_log
_do_resurrect_save "$_opt_save_file"
_assert_eq "mixed save exact records" \
  $'pane\ts1\t1\nds-v1\ts1\tzsh\nds-v1\ts2\tzsh' "$(cat "$_opt_save_file")"
_assert_eq "mixed save probes the env by ID only for missing local options" \
  $'tmux show-environment -t $2 DS_MANAGED\ntmux show-environment -t $2 DS_SHELL_NAME\ntmux show-environment -t $3 DS_MANAGED' \
  "$(grep '^tmux show-environment ' <<<"$(_tmux_log)")"
export MOCK_DS_SHELL_NAME="bash"

echo ""
echo "=== Resurrect restore batching ==="

# Restore publishes a valid marker under real tmux 3.6 display-message
# semantics (`=session` targets answer empty with rc 0): session identity
# now comes from the batched query instead.
export MOCK_TMUX_36_DISPLAY_EMPTY=1
export MOCK_TMUX_SESSION_ID="\$7"
_opt_f1_file=$(_tmpdir)/opt-f1.txt
printf 'ds-v1\tf1sess\tbash\n' >"$_opt_f1_file"
export MOCK_SESSIONS="f1sess"
export MOCK_DS_MANAGED=""
export MOCK_DS_OPTION_MANAGED=""
_reset_tmux_log
_do_resurrect_restore "$_opt_f1_file"
_assert_contains "restore publishes valid marker under tmux 3.6 display-message" \
  "tmux set-option -t \$7 @ds_status_labels_version 1:\$7" "$(_tmux_log)"
unset MOCK_TMUX_36_DISPLAY_EMPTY MOCK_TMUX_SESSION_ID

# Records already reconciled for the recorded shell are skipped after a local
# shell check. Unknown names never result in a tmux lookup or edit.
export MOCK_TMUX_SESSION_ROWS=$'sk1\t$3\t1:$3\nsk2\t$4\t1:$4'
export MOCK_DS_SHELL_NAME="bash"
export MOCK_SESSIONS="sk1 sk2"
export MOCK_DS_MANAGED=""
export MOCK_DS_OPTION_MANAGED=" sk1 sk2"
_opt_skip_file=$(_tmpdir)/opt-skip.txt
printf 'ds-v1\tsk1\tbash\nds-v1\tsk2\tbash\nds-v1\tghost\tbash\n' \
  >"$_opt_skip_file"
_reset_tmux_log
_do_resurrect_restore "$_opt_skip_file"
_opt_skip_log=$(_tmux_log)
_assert_eq "restore skip takes one inventory" \
  "1" "$(grep -c '^tmux -u list-sessions -F ' <<<"$_opt_skip_log")"
_assert_not_contains "restore skip reconciles nothing" \
  "set-environment" "$_opt_skip_log"
_assert_eq "restore skip reads local shell for matched IDs only" \
  $'tmux show-options -t $3 -qv @ds_shell\ntmux show-options -t $4 -qv @ds_shell' \
  "$(grep '^tmux show-options ' <<<"$_opt_skip_log")"
_assert_contains "restore skip still marks server restore complete" \
  "$_resurrect_guard set-option -g @ds_resurrect_restored_at 1234567890" "$_opt_skip_log"
unset MOCK_TMUX_SESSION_ROWS

# A record whose shell differs from the session's is reconciled, not skipped.
export MOCK_TMUX_SESSION_ID="\$3"
export MOCK_DS_STATUS_LABELS_MARKER="1:\$3"
export MOCK_DS_SHELL_NAME="bash"
export MOCK_SESSIONS="sk1"
export MOCK_DS_MANAGED=""
export MOCK_DS_OPTION_MANAGED=" sk1"
_opt_shell_file=$(_tmpdir)/opt-shell.txt
printf 'ds-v1\tsk1\tzsh\n' >"$_opt_shell_file"
_reset_tmux_log
_do_resurrect_restore "$_opt_shell_file"
_assert_contains "restore shell mismatch reconciles" \
  "tmux set-environment -t \$3 DS_SHELL_NAME zsh" "$(_tmux_log)"
unset MOCK_DS_STATUS_LABELS_MARKER MOCK_TMUX_SESSION_ID
export MOCK_DS_SHELL_NAME="bash"

# Restore connect.conf
cat >"$CONF_DIR/connect.conf" <<'EOF'
# hostname    connect
desktop        -
fileserver           autossh
server1       ssh
EOF
