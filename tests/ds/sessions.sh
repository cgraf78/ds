# shellcheck shell=bash
# shellcheck disable=SC2317
: "${_ds_test_dir:?Run bash tests/ds-test}"

# ---------------------------------------------------------------------------
# Tests: Session naming
# ---------------------------------------------------------------------------

echo ""
echo "=== Session naming ==="

# The default session is "ds". Every other name is used as given: a dash has
# no meaning.

_reset_tmux_log
export MOCK_SESSIONS=""
export MOCK_DS_MANAGED=""
unset MOCK_TMUX_WINDOWS MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT_SET
SESSION="ds"
_do_session
log=$(_tmux_log)
_assert_contains "default → session 'ds'" "new-session -d -s ds" "$log"
_assert_contains "tags session with DS_MANAGED" "set-environment -t \$1 DS_MANAGED 1" "$log"
_assert_contains "new session publishes status marker by session ID" \
  "set-option -t \$1 @ds_status_labels_version $_DS_STATUS_LABELS_VERSION:\$1" "$log"
_assert_contains "display label includes host and session" \
  "set-option -t \$1 status-left [ $_DS_HOST_LABEL_FORMAT$_DS_HOST_LABEL_SEPARATOR#S ]" "$log"
_assert_contains "pane title hook keeps future windows host-free" \
  "set-hook -t \$1 $_DS_PANE_BORDER_HOOK set-window-option pane-border-format \" #{pane_current_command} \"" "$log"
_assert_contains "pane title repairs initial window" \
  "set-window-option -t %1 pane-border-format  #{pane_current_command}" "$log"
_assert_not_contains "display label does not rename session" "rename-session" "$log"

_reset_tmux_log
export MOCK_DS_MANAGED=""
SESSION="dev"
_do_session
log=$(_tmux_log)
_assert_contains "dev → session 'dev'" "new-session -d -s dev" "$log"

_reset_tmux_log
export MOCK_DS_MANAGED=""
SESSION="dev-work"
_do_session
log=$(_tmux_log)
_assert_contains "dev-work → session 'dev-work'" "new-session -d -s dev-work" "$log"

_reset_tmux_log
export MOCK_DS_MANAGED=""
SESSION="web-2"
_do_session
log=$(_tmux_log)
_assert_contains "web-2 → session 'web-2'" "new-session -d -s web-2" "$log"

# Any other name
_reset_tmux_log
export MOCK_DS_MANAGED=""
SESSION="myproject"
_do_session
log=$(_tmux_log)
_assert_contains "myproject → session 'myproject'" "new-session -d -s myproject" "$log"
_assert_contains "myproject tags with DS_MANAGED" "set-environment -t \$1 DS_MANAGED 1" "$log"

_assert_eq "status-left fallback adds host to short session format" \
  "[ $_DS_HOST_LABEL_FORMAT$_DS_HOST_LABEL_SEPARATOR#S ] " "$(_status_left_with_host '[ #S ] ')"
_assert_eq "status-left fallback adds host to long session format" \
  "[ $_DS_HOST_LABEL_FORMAT$_DS_HOST_LABEL_SEPARATOR#{session_name} ] " \
  "$(_status_left_with_host '[ #{session_name} ] ')"
_assert_eq "status-left fallback keeps existing host format" \
  "[ #H #S ] " "$(_status_left_with_host '[ #H #S ] ')"
_assert_eq "status-left fallback keeps existing host_short format" \
  "[ #{host_short} #S ] " "$(_status_left_with_host '[ #{host_short} #S ] ')"
_assert_eq "status-left fallback keeps existing alias host format" \
  "[ #{?@hostname_alias,#{@hostname_alias},#{host_short}} #S ] " \
  "$(_status_left_with_host '[ #{?@hostname_alias,#{@hostname_alias},#{host_short}} #S ] ')"
_assert_eq "status-left fallback keeps styled host before session" \
  "#[fg=green]#H#[default] #S" \
  "$(_status_left_with_host '#[fg=green]#H#[default] #S')"
_assert_eq "status-left fallback keeps styled host/session separator" \
  "#H #[fg=cyan]#S" "$(_status_left_with_host '#H #[fg=cyan]#S')"
_assert_eq "status-left fallback preserves surrounding style" \
  "#[fg=blue][ $_DS_HOST_LABEL_FORMAT$_DS_HOST_LABEL_SEPARATOR#S ] #[default]" \
  "$(_status_left_with_host '#[fg=blue][ #S ] #[default]')"
_assert_eq "pane border drops hostname alias prefix" \
  " #{pane_current_command} " \
  "$(_pane_border_without_host ' #{?@hostname_alias,#{@hostname_alias},#{host_short}}  #{pane_current_command} ')"
_assert_eq "pane border preserves style while dropping host" \
  "#[fg=blue] #{pane_current_command} " \
  "$(_pane_border_without_host '#[fg=blue] #{?@hostname_alias,#{@hostname_alias},#{host_short}}  #{pane_current_command} ')"
_assert_eq "pane border keeps app-only format" \
  " #{pane_current_command} " "$(_pane_border_without_host ' #{pane_current_command} ')"
_assert_eq "tmux command quoting preserves spaces and quotes" \
  '" x \"y\" z "' "$(_tmux_command_quote ' x "y" z ')"

# ---------------------------------------------------------------------------
# Tests: Existing session attachment
# ---------------------------------------------------------------------------

echo ""
echo "=== Session attachment ==="

export MOCK_DS_SHELL_UNSET=1
if _session_shell_name ds >/dev/null; then
  _fail "session shell: rejects tmux unset-environment sentinel"
else
  _pass "session shell: rejects tmux unset-environment sentinel"
fi
unset MOCK_DS_SHELL_UNSET

# The first list-sessions call cannot connect on a true cold start: creating
# the session starts tmux. Nothing may come between that and the setup, because
# a login waits for it.
_cold_server_file=$(_tmpdir)/server
export MOCK_TMUX_SERVER_FILE="$_cold_server_file"
SESSION="cold"
DS_NO_ATTACH=1
_reset_tmux_log
_do_session
_assert_eq "startup lock: a cold start sets the new session up at once" \
  "tmux set-environment" \
  "$(awk 'seen && /set-|show-|display-/ { print $1, $2; exit } /new-session -d -s cold/ { seen = 1 }' \
    <<<"$(_tmux_log)")"
_assert_contains "startup lock: a cold start marks its session" \
  "@ds_managed 1" "$(_tmux_log)"
rm "$_cold_server_file"
unset MOCK_TMUX_SERVER_FILE

export MOCK_TMUX_SESSION_ROWS=$'other\t$9\t1:$9'
export MOCK_SESSIONS="other"
SESSION="dev"
_runtime_dir=$(_tmpdir)
export XDG_RUNTIME_DIR="$_runtime_dir"
_reset_tmux_log
DS_NO_ATTACH=0 _do_session_with_startup_lock "$_runtime_dir/no-folder/created"
_assert_contains "startup lock: a session that cannot be noted is attached at once" \
  "attach-session -t '\$1'" "$(_tmux_log)"
_reset_tmux_log
DS_NO_ATTACH=0 _do_session_with_startup_lock "$_runtime_dir/created"
_assert_not_contains "startup lock: the caller attaches a session that was noted" \
  "attach-session" "$(_tmux_log)"
_assert_contains "startup lock: the note names the session" ":\$1" \
  "$(cat "$_runtime_dir/created" 2>/dev/null || true)"
if [[ -w /dev/full ]]; then
  ln -s /dev/full "$_runtime_dir/full"
  DS_NO_ATTACH=0 _do_session_with_startup_lock "$_runtime_dir/full"
  _assert_contains "startup lock: a full disk does not keep a session from its attach" \
    "attach-session -t '\$1'" "$(_tmux_log)"
  if [[ ! -L "$_runtime_dir/full" ]]; then
    _pass "startup lock: a full disk leaves no note"
  else
    _fail "startup lock: a full disk leaves no note"
  fi
fi
_lock_base=$(_startup_lock_base)
if [[ "$_lock_base" == "$_runtime_dir/ds/startup."?* ]]; then
  _pass "startup lock: the reboot-scoped lock has a hostname suffix"
else
  _fail "startup lock: the reboot-scoped lock has a hostname suffix"
fi
# A runtime folder that ds cannot use must not keep it from creating a session.
_lock_tmp=$(_tmpdir)
_lock_base_for() {
  TMPDIR="$_lock_tmp" XDG_RUNTIME_DIR="$1" _startup_lock_base
}
_lock_fallback="$_lock_tmp/ds-$(id -u)/startup."
# Root can write everywhere, and owns /tmp, which others can write to as well.
# It must not create a folder that belongs to somebody else.
if [[ $(id -u) -ne 0 ]]; then
  _assert_contains "startup lock: another user's runtime folder is not used" "$_lock_fallback" \
    "$(_lock_base_for /tmp)"
  mkdir -m 500 "$_lock_tmp/read-only"
  _assert_contains "startup lock: a read-only runtime folder is not used" "$_lock_fallback" \
    "$(_lock_base_for "$_lock_tmp/read-only")"
  _assert_contains "startup lock: a missing runtime folder is created" \
    "$_lock_tmp/new/ds/startup." "$(_lock_base_for "$_lock_tmp/new")"
  _assert_contains "startup lock: one that cannot be created is not used" "$_lock_fallback" \
    "$(_lock_base_for "$_lock_tmp/read-only/gone")"
fi
IFS=$'\t' read -r -a _lock_paths < <(_startup_lock_paths)
_lock_current=${_lock_paths[0]}
_lock_found=0
for _lock_path in "${_lock_paths[@]}"; do
  [[ -d "$_lock_path" ]] && _lock_found=1
done
if [[ "$_lock_found" == "0" ]]; then
  _pass "startup lock: it is always released"
else
  _fail "startup lock: it is always released"
fi
mkdir -p "${_lock_base%/*}" "$_lock_current"
if _acquire_startup_lock_with_attempts 1 >/dev/null 2>&1; then
  _fail "startup lock: a lock in use is not taken"
else
  _pass "startup lock: a lock in use is not taken"
fi
if [[ -d "$_lock_current" ]]; then
  _pass "startup lock: a lock in use is not removed"
else
  _fail "startup lock: a lock in use is not removed"
fi

# A lock folder of another user could be emptied or filled by that user. Only
# root can make one, so take a folder that belongs to root already.
if [[ $(id -u) -ne 0 && ! -O / && -d /usr ]]; then
  _assert_exit "startup lock: a folder of another user is refused" 1 \
    "$(
      _acquire_startup_lock_with_attempts 1 /usr/startup.host >/dev/null 2>&1
      echo "$?"
    )"
  _foreign_chmod=$(
    # shellcheck disable=SC2329 # called by the function under test
    chmod() { echo called; }
    _acquire_startup_lock_with_attempts 1 /usr/startup.host 2>/dev/null
  ) || true
  _assert_eq "startup lock: the rights of that folder are left alone" "" "$_foreign_chmod"
fi

# Model the affected uutils race after the competing holder's mkdir won:
# the plain command incorrectly returns success for the now-existing lock.
_lock_mkdir_bin=$(_tmpdir)
_lock_mkdir_native=$(type -P gnumkdir || type -P mkdir)
ln -s "$_lock_mkdir_native" "$_lock_mkdir_bin/gnumkdir"
cat >"$_lock_mkdir_bin/mkdir" <<'MOCK'
#!/usr/bin/env bash
[[ ${!#} != "$DS_TEST_BUSY_LOCK" ]] || exit 0
exec "$DS_TEST_NATIVE_MKDIR" "$@"
MOCK
chmod +x "$_lock_mkdir_bin/mkdir"

_racy_lock_status=0
PATH="$_lock_mkdir_bin:$PATH" DS_TEST_BUSY_LOCK="$_lock_current" \
  DS_TEST_NATIVE_MKDIR="$_lock_mkdir_native" \
  _acquire_startup_lock_with_attempts 1 >/dev/null 2>&1 || _racy_lock_status=$?
_assert_exit "startup lock: duplicate mkdir success cannot take a lock in use" \
  1 "$_racy_lock_status"
_racy_extra_locks=0
for _lock_path in "${_lock_paths[@]:1}"; do
  if [[ -d "$_lock_path" ]]; then
    _racy_extra_locks=$((_racy_extra_locks + 1))
    rmdir "$_lock_path"
  fi
done
_assert_eq "startup lock: a rejected caller creates no later buckets" \
  0 "$_racy_extra_locks"
rmdir "$_lock_current"

_racy_upterm_state=$(_tmpdir)
_racy_upterm_lock=$(DS_STATE_DIR="$_racy_upterm_state" _upterm_operation_lock_dir)
_racy_upterm_owner=""
DS_STATE_DIR="$_racy_upterm_state" _upterm_acquire_operation_lock _racy_upterm_owner
_racy_lock_status=0
(
  _racy_upterm_contender=""
  PATH="$_lock_mkdir_bin:$PATH" DS_TEST_BUSY_LOCK="$_racy_upterm_lock" \
    DS_TEST_NATIVE_MKDIR="$_lock_mkdir_native" DS_STATE_DIR="$_racy_upterm_state" \
    _upterm_acquire_operation_lock _racy_upterm_contender
) || _racy_lock_status=$?
_assert_exit "Upterm lifecycle: duplicate mkdir success cannot acquire a live operation" \
  2 "$_racy_lock_status"
_racy_upterm_records=("$_racy_upterm_lock"/owner.*)
_assert_eq "Upterm lifecycle: a rejected operation leaves the original owner alone" \
  "$_racy_upterm_lock/owner.$_racy_upterm_owner" "${_racy_upterm_records[*]}"
if [[ $_racy_lock_status == 2 ]]; then
  DS_STATE_DIR="$_racy_upterm_state" _upterm_release_operation_lock "$_racy_upterm_owner"
fi

# Handing the lock over must never look like damage to the next operation.
_lock_status=0
_upterm_operation_lock_file "$_racy_upterm_lock" _racy_upterm_file || _lock_status=$?
_assert_exit "Upterm lifecycle: a lock released before the check is only busy" 2 "$_lock_status"
_lock_status=0
(
  # shellcheck disable=SC2329 # acquisition publishes the owner through mv.
  mv() {
    local seen="" status=0
    _upterm_operation_lock_file "$_racy_upterm_lock" seen || status=$?
    printf '%s %s\n' "$status" "$seen" >"$_racy_upterm_state/before-publish"
    command mv "$@"
  }
  _racy_upterm_published=""
  DS_STATE_DIR="$_racy_upterm_state" _upterm_acquire_operation_lock _racy_upterm_published
  DS_STATE_DIR="$_racy_upterm_state" _upterm_release_operation_lock "$_racy_upterm_published"
) || _lock_status=$?
_assert_exit "Upterm lifecycle: a published owner can be released" 0 "$_lock_status"
_assert_file_content "Upterm lifecycle: no half-written owner is visible" \
  "2 " "$_racy_upterm_state/before-publish"
_lock_status=0
[[ ! -e "$_racy_upterm_lock" ]] || _lock_status=1
_assert_exit "Upterm lifecycle: release leaves no lock" 0 "$_lock_status"

# An owner that dies right after publishing its record can be recovered.
(
  # shellcheck disable=SC2329 # acquisition sets the modes after publishing.
  chmod() {
    [[ "${*: -1}" != "$_racy_upterm_lock"* ]] || kill -KILL "$BASHPID"
    command chmod "$@"
  }
  _racy_upterm_published=""
  DS_STATE_DIR="$_racy_upterm_state" _upterm_acquire_operation_lock _racy_upterm_published
) 2>/dev/null || true
_lock_status=0
[[ -d "$_racy_upterm_lock" ]] || _lock_status=1
_assert_exit "Upterm lifecycle: the dead owner left its lock" 0 "$_lock_status"
_lock_status=0
_racy_upterm_owner=""
DS_STATE_DIR="$_racy_upterm_state" _upterm_acquire_operation_lock _racy_upterm_owner ||
  _lock_status=$?
_assert_exit "Upterm lifecycle: an owner that died after publishing is replaced" 0 "$_lock_status"
if ((_lock_status == 0)); then
  DS_STATE_DIR="$_racy_upterm_state" _upterm_release_operation_lock "$_racy_upterm_owner"
else
  rm -rf "$_racy_upterm_lock"
fi

# Every kill takes the lock, so kills at the same time have to wait for it.
# The holder is this shell; the waiting stop runs in a child.
# shellcheck disable=SC2329 # _upterm_run_stop calls it.
_racy_upterm_stopped() { : >"$_racy_upterm_state/stopped"; }
_racy_upterm_stop() {
  DS_STATE_DIR="$_racy_upterm_state" _UPTERM_STOP_WAIT_SECONDS="$1" \
    _upterm_run_stop _racy_upterm_stopped
}
_racy_upterm_hold() {
  rm -f "$_racy_upterm_state/stopped"
  DS_STATE_DIR="$_racy_upterm_state" _upterm_acquire_operation_lock _racy_upterm_owner
}
_racy_upterm_hold
_racy_upterm_stop 30 >"$_racy_upterm_state/stop-output" 2>&1 &
_racy_upterm_pid=$!
_track_test_pid "$_racy_upterm_pid"
sleep 0.5
_assert_file_missing "Upterm stop: does not run beside another operation" \
  "$_racy_upterm_state/stopped"
_lock_status=0
kill -0 "$_racy_upterm_pid" 2>/dev/null || _lock_status=$?
_assert_exit "Upterm stop: waits while the lock is held" 0 "$_lock_status"
DS_STATE_DIR="$_racy_upterm_state" _upterm_release_operation_lock "$_racy_upterm_owner"
_lock_status=0
wait "$_racy_upterm_pid" || _lock_status=$?
_assert_exit "Upterm stop: succeeds once the lock is free" 0 "$_lock_status"
_assert_file_exists "Upterm stop: runs after the wait" "$_racy_upterm_state/stopped"
_assert_file_content "Upterm stop: waiting is silent" "" "$_racy_upterm_state/stop-output"

_racy_upterm_hold
_lock_status=0
_racy_upterm_output=$(_racy_upterm_stop 0 2>&1) || _lock_status=$?
_assert_exit "Upterm stop: gives up when the wait is over" 1 "$_lock_status"
_assert_contains "Upterm stop: giving up says why" \
  "another Upterm start is still in progress" "$_racy_upterm_output"
_assert_file_missing "Upterm stop: giving up changes nothing" "$_racy_upterm_state/stopped"
# Two stops in one command: the first uses up a short wait, and the second one,
# though allowed to wait long, gives up at once.
_lock_status=0
_racy_upterm_stop 1 >/dev/null 2>&1 || _lock_status=$?
_lock_started=$SECONDS
_racy_upterm_stop 30 >/dev/null 2>&1 || _lock_status="$_lock_status $?"
_assert_eq "Upterm stop: later stops do not add up their waits" \
  "1 1 0" "$_lock_status $((SECONDS - _lock_started >= 15))"
# With its wait not used up yet, as in a process of its own.
_UPTERM_STOP_DEADLINE=""
_lock_status=0
_lock_started=$SECONDS
DS_UPTERM_TTL_EXPIRY_TOKEN=token DS_UPTERM_EXPECTED_TOKEN=token \
  _racy_upterm_stop 30 >/dev/null 2>&1 || _lock_status=$?
_assert_eq "Upterm stop: expiry keeps its own retry" \
  "$_UPTERM_TTL_BUSY_EXIT 0" "$_lock_status $((SECONDS - _lock_started >= 15))"
DS_STATE_DIR="$_racy_upterm_state" _upterm_release_operation_lock "$_racy_upterm_owner"
_UPTERM_STOP_DEADLINE=$SECONDS
_racy_upterm_stop 30 >/dev/null 2>&1
_assert_eq "Upterm stop: a free lock ends the used-up wait" "" "$_UPTERM_STOP_DEADLINE"

# A lock that cannot be created at all is not another start.
_lock_status=0
_racy_upterm_output=$(
  # shellcheck disable=SC2329 # acquisition calls this failure double.
  _mkdir_lock() { return 1; }
  _racy_upterm_stop 0 2>&1
) || _lock_status=$?
_assert_exit "Upterm stop: a lock that cannot be created fails" 1 "$_lock_status"
_assert_contains "Upterm stop: a lock that cannot be created is named" \
  "cannot take the Upterm lifecycle lock" "$_racy_upterm_output"

_lock_now=$(_epoch_seconds)
_old_generation=$((_lock_now / 10 - 5))
_old_locks=()
for _lock_offset in 0 1 2 3 4; do
  _old_lock="$_lock_base.$((_old_generation + _lock_offset))"
  mkdir "$_old_lock"
  _old_locks+=("$_old_lock")
done
_lock_token=$(_acquire_startup_lock_with_attempts 1)
_release_startup_lock "$_lock_token"
_old_lock_found=1
for _old_lock in "${_old_locks[@]}"; do
  [[ -d "$_old_lock" ]] || _old_lock_found=0
done
if [[ "$_old_lock_found" == "1" ]]; then
  _pass "startup lock: expired crash residue is ignored"
else
  _fail "startup lock: expired crash residue is ignored"
fi
rmdir "${_old_locks[@]}"
unset XDG_RUNTIME_DIR

# The session can appear while a caller waits for the lock.
export MOCK_TMUX_SESSION_ROWS=$'dev\t$9\t'
export MOCK_SESSIONS="dev"
rm -f "$_runtime_dir/created"
_reset_tmux_log
DS_NO_ATTACH=0 _do_session_with_startup_lock "$_runtime_dir/created"
_assert_not_contains "startup lock: a session that appeared meanwhile is not created again" \
  "new-session" "$(_tmux_log)"
_assert_contains "startup lock: a session that appeared meanwhile is the target" ":\$9" \
  "$(cat "$_runtime_dir/created" 2>/dev/null || true)"
unset MOCK_TMUX_SESSION_ROWS MOCK_SESSIONS
# shellcheck disable=SC2034  # sourced helpers read this global dynamically.
DS_NO_ATTACH=0

_lock_host_tools=$(_tmpdir)
_lock_no_host_tools=$(_tmpdir)
cat >"$_lock_host_tools/uname" <<'SH'
#!/bin/sh
[ "$1" = -n ] || exit 2
printf '%s\n' fixture.node.test
SH
chmod +x "$_lock_host_tools/uname"
_lock_host_base=$(PATH="$_lock_host_tools" XDG_RUNTIME_DIR="$_runtime_dir" \
  _startup_lock_base 2>&1)
_assert_eq "startup lock: the lock uses the full kernel hostname without hostname(1)" \
  "$_runtime_dir/ds/startup.fixture.node.test" "$_lock_host_base"
_lock_host_status=0
PATH="$_lock_no_host_tools" XDG_RUNTIME_DIR="$_runtime_dir" \
  _startup_lock_base >/dev/null 2>&1 || _lock_host_status=$?
_assert_exit "startup lock: no host identity means no lock" 1 "$_lock_host_status"

unset MOCK_SESSIONS MOCK_DS_MANAGED MOCK_DS_SHELL_NAME

# The public warm path is invoked frequently from shell navigation. A current
# status-label marker lets one exact session query serve both existence and
# reconciliation checks, independent of the number of windows.
export MOCK_SESSIONS="ds"
export MOCK_TMUX_SESSION_ROWS=$'ds-old\t$7\t0:$7\nds\t$8\t1:$8'
unset MOCK_TMUX_LOCAL_STATUS_LEFT MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT
unset MOCK_TMUX_LOCAL_STATUS_LEFT_SET MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT_SET
_session_query="tmux -u list-sessions -F $_DS_TMUX_SESSION_FORMAT"
_guarded_attach="tmux if-shell -F -t \$8 #{==:$_DS_TMUX_IDENTITY_FORMAT,12:1234567890:\$8} attach-session -t '\$8' run-shell 'exit 1'"
for _warm_windows in '%1' $'%1\n%2\n%3\n%4\n%5'; do
  _reset_tmux_log
  export MOCK_TMUX_WINDOWS="$_warm_windows"
  HOME="$TEST_HOME" DS_STATE_DIR="$DS_STATE_DIR" DS_SOURCED="" \
    "$SCRIPT_DIR/../bin/ds" --no-attach :ds
  _warm_log=$(_tmux_log)
  _assert_eq "warm public no-attach uses one tmux query (${_warm_windows//$'\n'/,})" \
    "$_session_query" "$_warm_log"
done

_reset_tmux_log
export MOCK_TMUX_WINDOWS="%1"
TMUX="" HOME="$TEST_HOME" DS_STATE_DIR="$DS_STATE_DIR" DS_SOURCED="" \
  "$SCRIPT_DIR/../bin/ds" :ds
_assert_eq "warm public attach uses one query plus guarded attach" \
  "$_session_query"$'\n'"$_guarded_attach" "$(_tmux_log)"

# A missing, old, or same-version marker from a replaced tmux session performs
# reconciliation only for a managed session and publishes the version bound to
# the current session ID.
export MOCK_DS_MANAGED="ds"
for _legacy_case in missing old session-id; do
  _reset_tmux_log
  case "$_legacy_case" in
    missing)
      export MOCK_TMUX_SESSION_ROWS=$'ds\t$8\t'
      ;;
    old)
      export MOCK_TMUX_SESSION_ROWS=$'ds\t$8\t0:$8'
      ;;
    session-id)
      export MOCK_TMUX_SESSION_ROWS=$'ds\t$8\t1:$7'
      ;;
  esac
  export MOCK_TMUX_WINDOWS="%1"
  HOME="$TEST_HOME" DS_STATE_DIR="$DS_STATE_DIR" DS_SOURCED="" \
    "$SCRIPT_DIR/../bin/ds" --no-attach :ds
  _legacy_log=$(_tmux_log)
  _assert_contains "legacy labels ($_legacy_case): reconciles pane hook" \
    "tmux set-hook -t \$8 $_DS_PANE_BORDER_HOOK" "$_legacy_log"
  _assert_eq "legacy labels ($_legacy_case): publishes marker last" \
    "tmux set-option -t \$8 @ds_status_labels_version 1:\$8" \
    "$(tail -n 1 <<<"$_legacy_log")"
done

# Local options remain authoritative even when a legacy five-window session is
# reconciled. Every window is inspected, but none of its local values is reset.
_reset_tmux_log
export MOCK_TMUX_SESSION_ROWS=$'ds\t$8\t'
export MOCK_TMUX_WINDOWS=$'%1\n%2\n%3\n%4\n%5'
export MOCK_TMUX_LOCAL_STATUS_LEFT="[ custom ] "
export MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT=" custom-pane "
HOME="$TEST_HOME" DS_STATE_DIR="$DS_STATE_DIR" DS_SOURCED="" \
  "$SCRIPT_DIR/../bin/ds" --no-attach :ds
_local_override_log=$(_tmux_log)
_assert_not_contains "legacy labels: preserves local status-left" \
  "tmux set-option -t \$8 status-left" "$_local_override_log"
_assert_not_contains "legacy labels: preserves all local pane borders" \
  "tmux set-window-option -t %" "$_local_override_log"
_assert_eq "legacy labels: inspects all five local pane borders" \
  "10" "$(grep -c '^tmux show-window-options ' <<<"$_local_override_log")"
_assert_not_contains "legacy labels: window-option queries avoid invalid -q" \
  "tmux show-window-options -q" "$_local_override_log"
_assert_eq "legacy labels: publishes after preserving local overrides" \
  "tmux set-option -t \$8 @ds_status_labels_version 1:\$8" \
  "$(tail -n 1 <<<"$_local_override_log")"
unset MOCK_TMUX_LOCAL_STATUS_LEFT MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT

# A failed reconciliation is advisory for attach behavior but must not claim
# the session is current. With the marker still absent, the next call retries.
_reset_tmux_log
export MOCK_TMUX_WINDOWS="%1"
export MOCK_TMUX_FAIL_SET_HOOK=1
TMUX="" HOME="$TEST_HOME" DS_STATE_DIR="$DS_STATE_DIR" DS_SOURCED="" \
  "$SCRIPT_DIR/../bin/ds" :ds
_failed_label_log=$(_tmux_log)
_assert_contains "failed labels: still attaches" "attach-session -t '\$8'" "$_failed_label_log"
_assert_not_contains "failed labels: does not publish marker" \
  "tmux set-option -t \$8 @ds_status_labels_version" "$_failed_label_log"

_reset_tmux_log
unset MOCK_TMUX_FAIL_SET_HOOK
TMUX="" HOME="$TEST_HOME" DS_STATE_DIR="$DS_STATE_DIR" DS_SOURCED="" \
  "$SCRIPT_DIR/../bin/ds" :ds
_retry_label_log=$(_tmux_log)
_assert_contains "failed labels: next call retries reconciliation" \
  "tmux set-hook -t \$8 $_DS_PANE_BORDER_HOOK" "$_retry_label_log"
_assert_contains "failed labels: successful retry publishes marker" \
  "tmux set-option -t \$8 @ds_status_labels_version 1:\$8" "$_retry_label_log"
_assert_eq "failed labels: successful retry still attaches last" \
  "$_guarded_attach" "$(tail -n 1 <<<"$_retry_label_log")"

# Persist the mock marker like tmux does. The first call repairs a legacy
# session; the second must observe the published marker and take the warm path.
_marker_state=$(_tmpdir)/status-labels-marker
export MOCK_DS_STATUS_LABELS_STATE_FILE="$_marker_state"
export MOCK_TMUX_SESSION_ID="\$8"
export MOCK_SESSIONS="ds"
unset MOCK_TMUX_SESSION_ROWS
HOME="$TEST_HOME" DS_STATE_DIR="$DS_STATE_DIR" DS_SOURCED="" \
  "$SCRIPT_DIR/../bin/ds" --no-attach :ds
_assert_eq "status marker: successful reconciliation persists by session ID" \
  "$_DS_STATUS_LABELS_VERSION:\$8" "$(<"$_marker_state")"
_reset_tmux_log
HOME="$TEST_HOME" DS_STATE_DIR="$DS_STATE_DIR" DS_SOURCED="" \
  "$SCRIPT_DIR/../bin/ds" --no-attach :ds
_assert_eq "status marker: persisted state enables the next warm path" \
  "$_session_query" "$(_tmux_log)"
unset MOCK_DS_STATUS_LABELS_STATE_FILE MOCK_TMUX_SESSION_ID MOCK_SESSIONS MOCK_DS_MANAGED

unset MOCK_TMUX_SESSION_ROWS MOCK_TMUX_WINDOWS

# An existing native session attaches as-is, even with no label marker.
_reset_tmux_log
export MOCK_SESSIONS="ds"
SESSION="ds"
unset TMUX 2>/dev/null || true
unset MOCK_TMUX_WINDOWS MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT_SET
_do_session
log=$(_tmux_log)
_assert_contains "existing native session: attaches" "attach-session -t '\$1'" "$log"
_assert_eq "existing native session: no setup or ownership changes" "" \
  "$(grep -E '^tmux (new-|set-|rename-|split-window|send-keys)' <<<"$log" || true)"

# An existing legacy ds session keeps its layout and refreshes stale labels.
_reset_tmux_log
export MOCK_DS_MANAGED="ds"
_do_session
log=$(_tmux_log)
_assert_contains "existing managed session: attaches" "attach-session -t '\$1'" "$log"
_assert_not_contains "existing managed session: no new-session" "new-session" "$log"
_assert_contains "existing session: refreshes display label" \
  "set-option -t \$1 status-left [ $_DS_HOST_LABEL_FORMAT$_DS_HOST_LABEL_SEPARATOR#S ]" "$log"
_assert_contains "existing session: refreshes future pane titles" \
  "set-hook -t \$1 $_DS_PANE_BORDER_HOOK set-window-option pane-border-format \" #{pane_current_command} \"" "$log"
_assert_contains "existing session: refreshes current pane title" \
  "set-window-option -t %1 pane-border-format  #{pane_current_command}" "$log"
_assert_not_contains "existing session: display label does not rename session" "rename-session" "$log"

_reset_tmux_log
export MOCK_TMUX_WINDOWS=$'%1\n%2'
_do_session
log=$(_tmux_log)
_assert_contains "existing session: refreshes first existing window" \
  "set-window-option -t %1 pane-border-format  #{pane_current_command}" "$log"
_assert_contains "existing session: refreshes second existing window" \
  "set-window-option -t %2 pane-border-format  #{pane_current_command}" "$log"
unset MOCK_TMUX_WINDOWS

_reset_tmux_log
export MOCK_TMUX_LOCAL_STATUS_LEFT="[ custom ] "
export MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT=" custom-pane "
_do_session
log=$(_tmux_log)
_assert_not_contains "existing session: keeps local status-left override" \
  "set-option -t \$1 status-left" "$log"
_assert_contains "existing session: still installs pane hook with local pane override" \
  "set-hook -t \$1 $_DS_PANE_BORDER_HOOK" "$log"
_assert_not_contains "existing session: keeps current local pane-border override" \
  "set-window-option -t %1 pane-border-format" "$log"
unset MOCK_TMUX_LOCAL_STATUS_LEFT MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT

_reset_tmux_log
export MOCK_TMUX_LOCAL_STATUS_LEFT_SET=1
export MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT_SET=1
_do_session
log=$(_tmux_log)
_assert_not_contains "existing session: keeps empty local status-left override" \
  "set-option -t \$1 status-left" "$log"
_assert_not_contains "existing session: keeps empty local pane-border override" \
  "set-window-option -t %1 pane-border-format" "$log"
unset MOCK_TMUX_LOCAL_STATUS_LEFT_SET MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT_SET

# Inside tmux: switch-client instead of attach
_reset_tmux_log
export TMUX="/tmp/tmux-test/default,12345,0"
_do_session
log=$(_tmux_log)
_assert_contains "inside tmux: switch-client" "switch-client -t '\$1'" "$log"
_assert_not_contains "inside tmux: no attach" "attach-session -t" "$log"
unset TMUX MOCK_SESSIONS MOCK_DS_MANAGED

# ---------------------------------------------------------------------------
# Tests: List sessions
# ---------------------------------------------------------------------------

echo ""
echo "=== List sessions ==="

export MOCK_TMUX_LS="myproject
work
other-session"
export MOCK_DS_MANAGED=" myproject work"

result=$(_do_list)
_assert_contains "list shows managed session myproject" "myproject:" "$result"
_assert_contains "list shows managed session work" "work:" "$result"
_assert_contains "list shows native session" "other-session:" "$result"

export MOCK_TMUX_LS="only-unmanaged"
export MOCK_DS_MANAGED=""
result=$(_do_list)
_assert_eq "list shows a native-only server" "only-unmanaged: 3 windows (detached)" "$result"

export MOCK_TMUX_LS=""
export MOCK_DS_MANAGED=""
result=$(_do_list)
_assert_contains "empty list shows message" "no active tmux sessions" "$result"

# Info column is read from the combined query (not a second per-session lookup).
export MOCK_TMUX_LS="a
b
c
d"
export MOCK_DS_MANAGED=" a b c d"
_reset_tmux_log
result=$(_do_list)
_assert_contains "list: info column populated" "a: 3 windows (detached)" "$result"
# Listing must query the inventory exactly once regardless of the
# number of sessions. The old code re-ran `tmux ls` per session (O(n^2)).
_ls_count=$(_tmux_log | grep -c '^tmux -u list-sessions')
_assert_eq "list: single inventory call for 4 sessions" "1" "$_ls_count"

# ---------------------------------------------------------------------------
# Tests: Kill session
# ---------------------------------------------------------------------------

echo ""
echo "=== Kill session ==="

# Kill with explicit session
_reset_tmux_log
unset MOCK_TMUX_LS
export MOCK_SESSIONS="myproject"
SESSION="myproject"
result=$(_do_kill)
log=$(_tmux_log)
_assert_contains "kill explicit: kills target" "kill-session -t '\$1'" "$log"
_assert_contains "kill explicit: reports killed" "killed myproject" "$result"

# Kill nonexistent session
export MOCK_SESSIONS=""
export MOCK_TMUX_LS=""
# shellcheck disable=SC2034 # Sourced ds functions read this global.
SESSION="nosuch"
result=$( (_do_kill) 2>&1 || true)
_assert_contains "kill nonexistent: error message" "no session 'nosuch' — active sessions:" "$result"

# ---------------------------------------------------------------------------
# Tests: Kill all sessions
# ---------------------------------------------------------------------------

echo ""
echo "=== Kill all sessions ==="

export MOCK_TMUX_LS="myproject
work
other-session"
export MOCK_DS_MANAGED=" myproject work"
_reset_tmux_log
result=$(_do_killall)
log=$(_tmux_log)
_assert_contains "killall: kills myproject" "kill-session -t '\$1'" "$log"
_assert_contains "killall: kills work" "kill-session -t '\$2'" "$log"
_assert_not_contains "killall: skips unmanaged" "kill-session -t '\$3'" "$log"

export MOCK_TMUX_LS="unmanaged-only"
export MOCK_DS_MANAGED=""
_reset_tmux_log
result=$(_do_killall)
_assert_contains "killall no managed: shows message" "no active ds sessions" "$result"

export MOCK_TMUX_LS=""
export MOCK_DS_MANAGED=""
result=$(_do_killall)
_assert_contains "killall empty: shows message" "no active ds sessions" "$result"
