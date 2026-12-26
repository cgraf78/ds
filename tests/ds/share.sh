# shellcheck shell=bash
# shellcheck disable=SC2317
: "${_ds_test_dir:?Run bash tests/ds-test}"

# ---------------------------------------------------------------------------
# Tests: Upterm sharing backend
# ---------------------------------------------------------------------------

echo ""
echo "=== Upterm sharing backend ==="

# _share_start launches upterm host in the background and polls for an admin
# socket. The mock upterm executes the hosted command to create it, and
# responds to "session current" with share info. Here we verify core behavior.

_reset_tmux_log
export MOCK_SESSIONS=""
export MOCK_DS_MANAGED=""
SESSION="ds"
DS_SHARE_VIA=""
DS_NO_ATTACH=1
DS_SHARE_INFO_FILE="$(_default_share_info_file)"
DS_UPTERM_PID_FILE="$(_upterm_pid_file)"
result=$(_do_session 2>&1)
log=$(_tmux_log)
_assert_contains "no-attach: creates tmux session" "tmux new-session -d -s ds" "$log"
_assert_not_contains "no-attach: skips local attach" "attach-session -t" "$log"
_assert_not_contains "no-attach: skips client switch" "switch-client -t" "$log"

# Test --share action with existing session
_reset_tmux_log
SEQ_LOG="$MOCK_BIN/seq.log"
: >"$SEQ_LOG"
cat >"$MOCK_BIN/seq" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SEQ_LOG"
exit 127
MOCK
chmod +x "$MOCK_BIN/seq"
export SEQ_LOG
export MOCK_SESSIONS="ds"
DS_SHARE_VIA="upterm"
DS_UPTERM_GITHUB_USER="testuser"
DS_UPTERM_SHARE_TTL="0" # disable TTL for this test to avoid background watchers
SESSION="ds"
HOST=""
# _do_share calls _share_start, which runs the full share flow with mock upterm
result=$(_do_share 2>&1) || true
_assert_not_contains "share action: no 'no session' error for existing session" "no session" "$result"
_assert_eq "share action: polling does not require external seq" "" "$(cat "$SEQ_LOG")"
rm -f "$MOCK_BIN/seq"

# Test --share action with nonexistent session
_reset_tmux_log
export MOCK_SESSIONS=""
SESSION="nonexistent"
HOST=""
result=$(_do_share 2>&1) || true
_assert_contains "share action: error for nonexistent session" "no session" "$result"

# Clean up state from the share test through the token-owning lifecycle path.
set +e
initial_share_stop_output=$(_share_stop "ds" 2>&1)
initial_share_stop_rc=$?
set -e
if ((initial_share_stop_rc == 0)); then
  _pass "unshare: initial share cleanup succeeds"
else
  _fail "unshare: initial share cleanup failed: $initial_share_stop_output"
fi

# Reuse the real Upterm lifecycle and its network-free upterm stand-in. The
# target lookup is supplied by ds and tested separately with private servers.
_test_upterm_target_cleanup() (
  FAIL=0
  local current="12:100:\$1" other_server="13:100:\$1" restarted="12:101:\$1"
  local replacement="12:100:\$2" selected log_dir push_log rc output
  local change_after_lookup="" session_file owner_file stale_token
  log_dir=$(_tmpdir) || return 1
  push_log="$log_dir/push"
  selected="$other_server"
  # shellcheck disable=SC2329 # The sourced backend calls the ds lookup.
  _tmux_session_identity() {
    [[ -d "$(_upterm_operation_lock_dir)" && "$1" == "${selected##*:}" ]] || return 1
    if [[ -n "$change_after_lookup" ]]; then
      if [[ -f "$change_after_lookup" ]]; then
        printf '%s\n' "$other_server"
        return
      fi
      : >"$change_after_lookup"
    fi
    printf '%s\n' "$selected"
  }
  # shellcheck disable=SC2329 # The remote cleanup path calls both doubles.
  _upterm_source_host() { printf 'fixture\n'; }
  # shellcheck disable=SC2329
  ssh() { printf '%s\n' "${*: -1}" >"$push_log"; }

  rc=0
  _share_stop_target shared "$current" >"$log_dir/empty" 2>&1 || rc=$?
  _assert_exit "share target: no lifecycle is a successful no-op" 0 "$rc"
  # shellcheck disable=SC2329 # The scoped stop calls this action under its lock.
  _scoped_kill_callback() {
    [[ -d "$(_upterm_operation_lock_dir)" && ! -e "$DS_SHARE_INFO_FILE" ]] || return 1
    : >"$log_dir/killed"
  }
  rc=0
  _share_stop_target shared "$current" _scoped_kill_callback >"$log_dir/empty-kill" 2>&1 || rc=$?
  _assert_exit "share target: empty-lifecycle kill can run under the lock" 0 "$rc"
  _assert_file_exists "share target: kill ran before unlocking" "$log_dir/killed"
  rm -f "$log_dir/killed"
  rc=0
  MOCK_UPTERM_SLEEP=30 _share_start shared "$current" >"$log_dir/stale" 2>&1 || rc=$?
  _assert_exit "share target: start rejects a changed lifetime under the lock" 1 "$rc"
  _assert_file_missing "share target: stale selection publishes no connection info" "$DS_SHARE_INFO_FILE"
  _share_stop shared >/dev/null 2>&1 || return 1

  selected="$current"
  change_after_lookup="$log_dir/lookup"
  : >"$TMUX_LOG"
  rc=0
  MOCK_UPTERM_SLEEP=30 _share_start shared "$current" >"$log_dir/late-drift" 2>&1 || rc=$?
  _assert_exit "share target: startup catches target drift after the first probe" 1 "$rc"
  _assert_not_contains "share target: late drift does not start the Upterm host" \
    'upterm host' "$(<"$TMUX_LOG")"
  _assert_file_missing "share target: late drift leaves no lifecycle reservation" \
    "$(_upterm_known_hosts_owner_file)"
  change_after_lookup=""
  if ! MOCK_UPTERM_SLEEP=30 _share_start shared "$current" >"$log_dir/start" 2>&1; then
    cat "$log_dir/late-drift" "$log_dir/start" >&2
    return 1
  fi
  _assert_eq "share target: listing still returns the stored name" shared "$(_share_current_session)"
  rc=0
  _share_stop_target shared "$other_server" >"$log_dir/other" 2>&1 || rc=$?
  _assert_exit "share target: another server with the same name and ID is ignored" 0 "$rc"
  _assert_file_exists "share target: another server leaves the share published" "$DS_SHARE_INFO_FILE"
  rc=0
  _share_stop_target shared "$restarted" >"$log_dir/restarted" 2>&1 || rc=$?
  _assert_exit "share target: a restarted server with a reused PID and ID is ignored" 0 "$rc"
  _assert_file_exists "share target: a restarted server leaves the share published" "$DS_SHARE_INFO_FILE"
  rc=0
  _share_stop_target shared "$replacement" >"$log_dir/replacement" 2>&1 || rc=$?
  _assert_exit "share target: a same-server replacement with the same name is ignored" 0 "$rc"
  _assert_file_exists "share target: replacement leaves the share published" "$DS_SHARE_INFO_FILE"

  session_file=$(_upterm_session_file)
  owner_file=$(_upterm_known_hosts_owner_file)
  _upterm_read_snapshot_owner "$owner_file" || return 1
  stale_token=00000000000000000000000000000000
  [[ "$stale_token" != "$_UPTERM_SNAPSHOT_TOKEN" ]] || stale_token=11111111111111111111111111111111
  mv "$session_file" "$log_dir/session" || return 1
  _upterm_write_session_file "$session_file" "$stale_token" shared "$current" || return 1
  rc=0
  _share_stop_target shared "$current" >"$log_dir/stale-token" 2>&1 || rc=$?
  _assert_exit "share target: exact identity from an obsolete lifecycle record is ignored" 0 "$rc"
  _assert_file_exists "share target: obsolete token leaves the active share published" "$DS_SHARE_INFO_FILE"
  mv "$log_dir/session" "$session_file" || return 1

  mv "$owner_file" "$log_dir/owner" || return 1
  printf 'malformed\n' >"$owner_file" || return 1
  rc=0
  _share_stop_target shared "$other_server" >"$log_dir/malformed-other" 2>&1 || rc=$?
  _assert_exit "share target: unrelated target ignores unreadable ownership" 0 "$rc"
  rc=0
  _share_stop_target shared "$current" >"$log_dir/malformed-match" 2>&1 || rc=$?
  _assert_exit "share target: matching target reports unreadable ownership" 1 "$rc"
  _assert_file_exists "share target: unreadable ownership leaves the share published" "$DS_SHARE_INFO_FILE"
  mv "$log_dir/owner" "$owner_file" || return 1

  selected="$other_server"
  rc=0
  _share_start shared "$other_server" >"$log_dir/refresh" 2>&1 || rc=$?
  _assert_exit "share target: same-name share on another server cannot renew the active share" 1 "$rc"

  selected="$current"
  rc=0
  _share_start renamed "$current" >"$log_dir/rename" 2>&1 || rc=$?
  _assert_exit "share target: the same lifetime can renew after a rename" 0 "$rc"
  rc=0
  DS_UPTERM_PUSH=mock-host _share_stop_target renamed "$current" _scoped_kill_callback >"$log_dir/stop" 2>&1 || rc=$?
  _assert_file_exists "share target: matched share is stopped before kill under the lock" "$log_dir/killed"
  _assert_exit "share target: match stops without reacquiring the lifecycle lock" 0 "$rc"
  if ((rc != 0)); then cat "$log_dir/stop" >&2; fi
  _assert_file_missing "share target: match removes share connection info" "$DS_SHARE_INFO_FILE"
  output=""
  [[ ! -f "$push_log" ]] || output=$(<"$push_log")
  _assert_contains "share target: renamed cleanup uses the originally published remote name" \
    'ds.upterm-fixture-shared.share' "$output"
  _share_stop shared >/dev/null 2>&1 || return 1

  if ! MOCK_UPTERM_SLEEP=30 _share_start legacy >"$log_dir/legacy" 2>&1; then
    cat "$log_dir/legacy" >&2
    return 1
  fi
  rc=0
  _share_stop_target legacy "$current" >"$log_dir/legacy-auto" 2>&1 || rc=$?
  _assert_exit "share target: name-only legacy record is ignored" 0 "$rc"
  _assert_file_exists "share target: legacy share remains published" "$DS_SHARE_INFO_FILE"
  rc=0
  _share_stop legacy >"$log_dir/legacy-explicit" 2>&1 || rc=$?
  _assert_exit "share target: legacy share still supports explicit unshare" 0 "$rc"
  _assert_file_missing "share target: explicit unshare removes legacy connection info" "$DS_SHARE_INFO_FILE"
  ((FAIL == 0))
)
if _test_upterm_target_cleanup; then
  _pass "share target: scoped lifecycle checks"
else
  _fail "share target: scoped lifecycle checks"
fi

# Test --unshare action (no daemon running)
SESSION="ds"
HOST=""
set +e
result=$(_do_unshare 2>&1)
unshare_rc=$?
set -e
_assert_exit "unshare: no daemon is successful" 0 "$unshare_rc"
_assert_contains "unshare: reports not sharing" "not currently sharing" "$result"

# Test normalization of upterm host output variants (e.g., WSL fallback log parse)
result=$(_upterm_normalize_info $'Command: ssh token123@uptermd.upterm.dev')
_assert_contains "normalize upterm: command format" "ssh: ssh token123@uptermd.upterm.dev" "$result"

# Test reading share info directly from upterm log fallback
log_file="$(_tmpdir)/upterm.log"
printf '%s\n' 'Some startup text' 'Command: ssh abc123@uptermd.upterm.dev' >"$log_file"
result=$(_upterm_read_info_from_log "$log_file")
_assert_contains "log fallback: extracts ssh command" "ssh: ssh abc123@uptermd.upterm.dev" "$result"

# Test PID validation — _share_running rejects non-numeric PID files
pid_dir=$(_tmpdir)
DS_UPTERM_PID_FILE="$pid_dir/test.pid"

echo "not-a-pid" >"$DS_UPTERM_PID_FILE"
if _share_running; then
  _fail "share_running: rejects non-numeric PID"
else
  _pass "share_running: rejects non-numeric PID"
fi

echo "12345; rm -rf /" >"$DS_UPTERM_PID_FILE"
if _share_running; then
  _fail "share_running: rejects PID with injection"
else
  _pass "share_running: rejects PID with injection"
fi

echo "" >"$DS_UPTERM_PID_FILE"
if _share_running; then
  _fail "share_running: rejects empty PID"
else
  _pass "share_running: rejects empty PID"
fi

rm -f "$DS_UPTERM_PID_FILE"
if _share_running; then
  _fail "share_running: rejects missing PID file"
else
  _pass "share_running: rejects missing PID file"
fi

echo ""
echo "=== Inactive Upterm share probe ==="

inactive_probe_saved_state_dir="$DS_STATE_DIR"
inactive_probe_saved_pid_file="$DS_UPTERM_PID_FILE"
inactive_probe_saved_share_info="$DS_SHARE_INFO_FILE"
inactive_probe_root=$(_tmpdir)
inactive_probe_state="$inactive_probe_root/state"
inactive_probe_calls="$inactive_probe_root/calls"
inactive_probe_bin="$inactive_probe_root/bin"
inactive_probe_home="$inactive_probe_root/home"
inactive_probe_e2e_state="$inactive_probe_root/e2e-state"
inactive_probe_e2e_calls="$inactive_probe_root/e2e-calls"
command mkdir -p "$inactive_probe_state" "$inactive_probe_bin" \
  "$inactive_probe_home" "$inactive_probe_e2e_state"
cat >"$inactive_probe_bin/probe" <<'MOCK'
#!/usr/bin/env bash
tool=${0##*/}
printf '%s %s\n' "$tool" "$*" >>"$DS_TEST_INACTIVE_PROBE_CALLS"
case "$tool" in
  ps) exec "$DS_TEST_REAL_PS" "$@" ;;
  od) exec "$DS_TEST_REAL_OD" "$@" ;;
  mkdir | gnumkdir) exec "$DS_TEST_REAL_MKDIR" "$@" ;;
esac
exit 127
MOCK
chmod +x "$inactive_probe_bin/probe"
# Record the ownership protocol regardless of which mkdir name ds resolves.
for inactive_probe_tool in ps od mkdir gnumkdir; do
  ln -s probe "$inactive_probe_bin/$inactive_probe_tool"
done
DS_STATE_DIR="$inactive_probe_state"
DS_UPTERM_PID_FILE="$inactive_probe_state/upterm.pid"
DS_SHARE_INFO_FILE="$inactive_probe_state/share-info"

# `_share_running` is also used before destructive actions, so even an empty
# state retains the exact lifecycle lock and process-identity protocol.
: >"$inactive_probe_calls"
export DS_TEST_INACTIVE_PROBE_CALLS="$inactive_probe_calls"
DS_TEST_REAL_PS="$(type -P ps)"
DS_TEST_REAL_OD="$(type -P od)"
DS_TEST_REAL_MKDIR="$(type -P mkdir)"
export DS_TEST_REAL_PS DS_TEST_REAL_OD DS_TEST_REAL_MKDIR
set +e
PATH="$inactive_probe_bin:$PATH" _share_running >/dev/null 2>&1
inactive_probe_rc=$?
set -e
_assert_exit "share_running: empty state reports inactive" 1 "$inactive_probe_rc"
_assert_contains "share_running: empty state retains process identity verification" \
  "ps -o lstart=" "$(cat "$inactive_probe_calls")"
_assert_contains "share_running: empty state retains random lock ownership" \
  "od -An -N16 -tx1 /dev/urandom" "$(cat "$inactive_probe_calls")"
_assert_contains "share_running: empty state retains lifecycle locking" \
  ".upterm.operation.lock" "$(cat "$inactive_probe_calls")"

# End-to-end list auto-detection must preserve the same process topology. Core
# startup may create the state directory, so assert specifically that Upterm
# never invokes ps/od or creates its operation lock.
export MOCK_TMUX_LS=ds MOCK_DS_MANAGED=ds
_run_inactive_probe_list() {
  : >"$inactive_probe_e2e_calls"
  set +e
  inactive_probe_e2e_output=$(
    HOME="$inactive_probe_home" \
      XDG_CONFIG_HOME="$inactive_probe_home/config" \
      DS_STATE_DIR="$inactive_probe_e2e_state" \
      DS_UPTERM_PID_FILE="${inactive_probe_e2e_pid_file:-}" \
      DS_SHARE_INFO_FILE="" \
      DS_LIB_DIR="$SCRIPT_DIR/../lib/plugins" \
      DS_SOURCED="" \
      TMUX_LOG="$TMUX_LOG" \
      DS_TEST_INACTIVE_PROBE_CALLS="$inactive_probe_e2e_calls" \
      DS_TEST_REAL_PS="$(type -P ps)" \
      DS_TEST_REAL_OD="$(type -P od)" \
      DS_TEST_REAL_MKDIR="$(type -P mkdir)" \
      PATH="$inactive_probe_bin:$MOCK_BIN:$PATH" \
      bash "$SCRIPT_DIR/../bin/ds" -l 2>&1
  )
  inactive_probe_e2e_rc=$?
  set -e
}
inactive_probe_e2e_pid_file=""
_run_inactive_probe_list
_assert_exit "list: empty Upterm state succeeds" 0 "$inactive_probe_e2e_rc"
_assert_contains "list: empty Upterm state retains managed sessions" \
  "ds: 3 windows (detached)" "$inactive_probe_e2e_output"
_assert_eq "list: empty Upterm state performs no process identity probe" \
  "" "$(grep -E '^(ps|od) ' "$inactive_probe_e2e_calls" || true)"
_assert_not_contains "list: empty Upterm state creates no lifecycle lock" \
  ".upterm.operation.lock" "$(cat "$inactive_probe_e2e_calls")"

# Every lifecycle artifact remains fail-closed during list auto-detection: even
# malformed or orphaned evidence must enter `_share_running` and its exact
# locked reconciliation path.
for inactive_probe_evidence in pid owner owner-temp operation-lock launch control ttl; do
  inactive_probe_e2e_state=$(_tmpdir)
  inactive_probe_e2e_pid_file=""
  inactive_probe_prefix="$inactive_probe_e2e_state/ds"
  inactive_probe_owner="${inactive_probe_prefix}.upterm.known_hosts.owner"
  case "$inactive_probe_evidence" in
    pid)
      inactive_probe_e2e_pid_file="$inactive_probe_e2e_state/custom-upterm.pid"
      printf 'malformed\n' >"$inactive_probe_e2e_pid_file"
      ;;
    owner)
      ln -s missing-owner "$inactive_probe_owner"
      ;;
    owner-temp)
      : >"${inactive_probe_owner}.bad.bad.bad.new"
      ;;
    operation-lock)
      ln -s missing-lock "${inactive_probe_prefix}.upterm.operation.lock"
      ;;
    launch)
      : >"${inactive_probe_prefix}.upterm.launch.bad-token"
      ;;
    control)
      command mkdir "${inactive_probe_prefix}.upterm.control.bad-token"
      ;;
    ttl)
      command mkdir "${inactive_probe_prefix}.upterm.ttl.bad-token"
      ;;
  esac
  _run_inactive_probe_list
  _assert_exit "list: $inactive_probe_evidence evidence preserves output" \
    0 "$inactive_probe_e2e_rc"
  _assert_contains \
    "list: $inactive_probe_evidence evidence uses locked reconciliation" \
    "ps -o lstart=" "$(cat "$inactive_probe_e2e_calls")"
done

DS_STATE_DIR="$inactive_probe_saved_state_dir"
DS_UPTERM_PID_FILE="$inactive_probe_saved_pid_file"
DS_SHARE_INFO_FILE="$inactive_probe_saved_share_info"
unset inactive_probe_tool inactive_probe_evidence MOCK_TMUX_LS MOCK_DS_MANAGED
unset DS_TEST_INACTIVE_PROBE_CALLS DS_TEST_REAL_PS DS_TEST_REAL_OD
unset DS_TEST_REAL_MKDIR

# Test _share_load_config reads share-upterm.conf
cat >"$CONF_DIR/share-upterm.conf" <<'EOF'
# test config
server=myupterm.internal:2222
known-hosts=/path/to/known_hosts
private-key=/path/to/key
github-user=testghuser
authorized-keys=/path/to/authorized_keys
push=user@remotehost
EOF

# Clear env vars so config values take effect
DS_UPTERM_HOST=""
DS_UPTERM_KNOWN_HOSTS=""
DS_UPTERM_PRIVATE_KEY=""
DS_UPTERM_GITHUB_USER=""
DS_UPTERM_AUTHORIZED_KEYS=""
DS_UPTERM_PUSH=""
_share_load_config
_assert_eq "config: server" "myupterm.internal:2222" "$DS_UPTERM_HOST"
_assert_eq "config: known-hosts" "/path/to/known_hosts" "$DS_UPTERM_KNOWN_HOSTS"
_assert_eq "config: private-key" "/path/to/key" "$DS_UPTERM_PRIVATE_KEY"
_assert_eq "config: github-user" "testghuser" "$DS_UPTERM_GITHUB_USER"
_assert_eq "config: authorized-keys" "/path/to/authorized_keys" "$DS_UPTERM_AUTHORIZED_KEYS"
_assert_eq "config: push" "user@remotehost" "$DS_UPTERM_PUSH"

# Env vars override config values
DS_UPTERM_HOST="envhost:3333"
DS_UPTERM_KNOWN_HOSTS="/env/known_hosts"
DS_UPTERM_PRIVATE_KEY="/env/key"
DS_UPTERM_GITHUB_USER="envuser"
DS_UPTERM_AUTHORIZED_KEYS="/env/authorized_keys"
DS_UPTERM_PUSH="envuser@envhost"
_share_load_config
_assert_eq "env override: server" "envhost:3333" "$DS_UPTERM_HOST"
_assert_eq "env override: known-hosts" "/env/known_hosts" "$DS_UPTERM_KNOWN_HOSTS"
_assert_eq "env override: private-key" "/env/key" "$DS_UPTERM_PRIVATE_KEY"
_assert_eq "env override: github-user" "envuser" "$DS_UPTERM_GITHUB_USER"
_assert_eq "env override: authorized-keys" "/env/authorized_keys" "$DS_UPTERM_AUTHORIZED_KEYS"
_assert_eq "env override: push" "envuser@envhost" "$DS_UPTERM_PUSH"

# share-ttl config key loaded
cat >"$CONF_DIR/share-upterm.conf" <<'EOF'
server=myupterm.internal:2222
share-ttl=1800
EOF
DS_UPTERM_HOST=""
DS_UPTERM_SHARE_TTL=""
_share_load_config
_assert_eq "config: share-ttl" "1800" "$DS_UPTERM_SHARE_TTL"

# Env var overrides share-ttl from config
DS_UPTERM_SHARE_TTL="600"
_share_load_config
_assert_eq "env override: share-ttl" "600" "$DS_UPTERM_SHARE_TTL"

# Missing config file is silently ignored
rm -f "$CONF_DIR/share-upterm.conf"
DS_UPTERM_HOST=""
DS_UPTERM_PUSH=""
DS_UPTERM_SHARE_TTL=""
_share_load_config
_assert_eq "missing config: server empty" "" "$DS_UPTERM_HOST"
_assert_eq "missing config: push empty" "" "$DS_UPTERM_PUSH"
_assert_eq "missing config: share-ttl empty" "" "$DS_UPTERM_SHARE_TTL"

_test_upterm_cancel_launch() {
  local stage="$1" scratch token control launcher launcher_identity="" status=0 child
  scratch=$(_tmpdir)
  token=$(_upterm_snapshot_token)
  control="$scratch/ds.upterm.control.$token"
  mkdir "$control"
  : >"$scratch/launch"
  # shellcheck disable=SC2016 # The fixture's fresh Bash owns the trap and positional parameters.
  BASH_ENV='' ENV='' bash -c '
    source "$1"
    stage=$2 token=$3 control=$4 gate=$5 owner=$BASHPID
    if [[ "$stage" == monitor ]]; then
      assignment="_UPTERM_MONITOR_CHILD=\$!"
    else
      assignment="_UPTERM_SUPERVISOR_MONITOR=\$!"
    fi
    interrupt_before_pid_assignment() {
      local child
      [[ "$BASHPID" == "$owner" && "$BASH_COMMAND" == "$assignment" ]] || return 0
      trap - DEBUG
      child=$!
      LC_ALL=C ps -o lstart= -p "$child" >"$DS_TEST_PID_LEDGER/$child" || exit 3
      printf "%s\n" "$child" >"$control/cancellation-child"
      builtin kill -TERM "$owner"
    }
    set -T
    trap interrupt_before_pid_assignment DEBUG
    if [[ "$stage" == monitor ]]; then
      _upterm_monitor_main "$token" "$control" /dev/null sleep 30
    else
      _upterm_supervisor_main "$token" "$control" "$gate" "$owner" unused sleep 30
    fi
  ' bash "$CONF_DIR/share-upterm.sh" "$stage" "$token" "$control" "$scratch/launch" \
    >"$scratch/output" 2>&1 &
  launcher=$!
  if _test_pid_identity "$launcher" launcher_identity &&
    ! _wait_for_test_pid_exit "$launcher" "$launcher_identity"; then
    _fail "Upterm $stage: startup cancellation did not return"
    _terminate_test_tree "$launcher" KILL
  fi
  wait "$launcher" || status=$?
  _assert_exit "Upterm $stage: cancellation during launch preserves TERM status" 143 "$status"
  if [[ -s "$control/cancellation-child" ]]; then
    child=$(<"$control/cancellation-child")
    _ingest_test_pid_ledger
    if _test_tracked_pid_still_live "$child"; then
      _fail "Upterm $stage: cancellation left its launched child running"
      kill -KILL "$child" 2>/dev/null || true
    else
      _pass "Upterm $stage: cancellation stops its launched child"
    fi
  else
    _fail "Upterm $stage: fixture did not reach the launch boundary: $(<"$scratch/output")"
  fi
}

_test_upterm_cancel_launch monitor
_test_upterm_cancel_launch supervisor

# Host-key preflight must verify existing trust, never replace it with
# unauthenticated ssh-keyscan output.
echo ""
echo "=== Upterm host-key verification ==="
if ! declare -F _upterm_verify_known_host >/dev/null; then
  _fail "host key: verification helper is available"
else
  _pass "host key: verification helper is available"

  # Exercise OpenSSH's real key parser for semantics that a fingerprint mock
  # cannot represent: certificates, revoked keys, and malformed CA entries.
  if [[ -n "$REAL_SSH_KEYGEN" ]]; then
    real_key_dir=$(_tmpdir)
    real_host_bin=$(_tmpdir)
    real_scan_log="$real_key_dir/ssh-keyscan.log"
    "$REAL_SSH_KEYGEN" -q -t ed25519 -N '' -f "$real_key_dir/host"
    "$REAL_SSH_KEYGEN" -q -t ed25519 -N '' -f "$real_key_dir/old-host"
    "$REAL_SSH_KEYGEN" -q -t rsa -b 2048 -N '' -f "$real_key_dir/rsa-host"
    "$REAL_SSH_KEYGEN" -q -t ed25519 -N '' -f "$real_key_dir/ca"
    "$REAL_SSH_KEYGEN" -q -t ecdsa -b 256 -N '' -f "$real_key_dir/ecdsa-host"
    "$REAL_SSH_KEYGEN" -q -s "$real_key_dir/ca" -I ds-test -h \
      -n example.test -V -1m:+1h "$real_key_dir/host.pub"
    "$REAL_SSH_KEYGEN" -q -s "$real_key_dir/ca" -I ds-test-rsa -h \
      -n example.test -V -1m:+1h "$real_key_dir/rsa-host.pub"
    real_host_key=$(awk '{print $1, $2}' "$real_key_dir/host.pub")
    real_old_host_key=$(awk '{print $1, $2}' "$real_key_dir/old-host.pub")
    real_rsa_host_key=$(awk '{print $1, $2}' "$real_key_dir/rsa-host.pub")
    real_host_cert=$(awk '{print $1, $2}' "$real_key_dir/host-cert.pub")
    real_rsa_host_cert=$(awk '{print $1, $2}' "$real_key_dir/rsa-host-cert.pub")
    real_ca_key=$(awk '{print $1, $2}' "$real_key_dir/ca.pub")
    real_ecdsa_key=$(awk '{print $1, $2}' "$real_key_dir/ecdsa-host.pub")

    cat >"$real_host_bin/ssh-keyscan" <<'MOCK'
#!/usr/bin/env bash
printf 'ssh-keyscan %s\n' "$*" >>"$REAL_SCAN_LOG"
for arg; do
  if [[ "$arg" == "-c" ]]; then
    printf '%s\n' "${REAL_SCAN_CERT:-}"
    exit 0
  fi
done
printf '%s\n' "${REAL_SCAN_DEFAULT:-}"
MOCK
    chmod +x "$real_host_bin/ssh-keyscan"
    export REAL_SCAN_LOG="$real_scan_log" REAL_SCAN_DEFAULT REAL_SCAN_CERT

    real_known_hosts="$real_key_dir/known_hosts"
    printf 'example.test %s\n' "$real_host_cert" >"$real_known_hosts"
    REAL_SCAN_DEFAULT="example.test $real_host_key"
    REAL_SCAN_CERT=""
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _fail "host key: a raw key cannot satisfy a direct certificate pin"
    else
      _pass "host key: a raw key cannot satisfy a direct certificate pin"
    fi

    : >"$real_scan_log"
    REAL_SCAN_CERT="$real_host_cert"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: direct certificate pins are rejected" 1 "$rc"
    _assert_contains "host key: direct certificate rejection is actionable" \
      "direct certificate pins are not supported" "$output"
    _assert_not_contains "host key: rejected direct certificates are not scanned" \
      "ssh-keyscan" "$(cat "$real_scan_log")"

    printf 'example.test %s\n' "$real_host_key" >"$real_known_hosts"
    REAL_SCAN_CERT="$real_host_cert"
    REAL_SCAN_DEFAULT="example.test $real_host_key"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: negotiated certificates fail before launch" 1 "$rc"
    _assert_contains "host key: negotiated certificate failure is actionable" \
      "host certificates are not supported" "$output"
    _assert_contains "host key: negotiated certificate names supported remediation" \
      "raw ED25519 host key" "$output"

    REAL_SCAN_CERT="$real_rsa_host_cert"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: negotiated RSA certificates fail before launch" 1 "$rc"
    _assert_contains "host key: negotiated RSA certificate failure is actionable" \
      "host certificates are not supported" "$output"

    printf 'example.test %s\n' "$real_ecdsa_key" >"$real_known_hosts"
    REAL_SCAN_DEFAULT="example.test $real_ecdsa_key"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: unsupported direct algorithms are rejected" 1 "$rc"
    _assert_contains "host key: unsupported direct algorithm is actionable" \
      "unsupported direct host key type: ecdsa-sha2-nistp256" "$output"

    printf 'example.test %s\nother.test ssh-ed25519 NOTBASE64\n' \
      "$real_host_key" >"$real_known_hosts"
    REAL_SCAN_DEFAULT="example.test $real_host_key"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: malformed unrelated records fail closed" 1 "$rc"
    _assert_contains "host key: malformed unrelated record identifies its line" \
      "$real_known_hosts:2" "$output"
    _assert_contains "host key: malformed unrelated record is actionable" \
      "malformed known-hosts key" "$output"

    printf 'example.test %s\n@unknown other.test %s\n' \
      "$real_host_key" "$real_host_key" >"$real_known_hosts"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: unknown markers fail closed" 1 "$rc"
    _assert_contains "host key: unknown marker identifies its line" \
      "$real_known_hosts:2" "$output"
    _assert_contains "host key: unknown marker is actionable" \
      "unsupported known-hosts marker" "$output"

    printf 'example.test %s\n[other.test %s\n' \
      "$real_host_key" "$real_host_key" >"$real_known_hosts"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: malformed host patterns fail closed" 1 "$rc"
    _assert_contains "host key: malformed host pattern identifies its line" \
      "$real_known_hosts:2" "$output"
    _assert_contains "host key: malformed host pattern is actionable" \
      "malformed known-hosts pattern" "$output"

    printf '# other.test ssh-ed25519 NOTBASE64\n\nexample.test %s\n' \
      "$real_host_key" >"$real_known_hosts"
    REAL_SCAN_CERT=""
    REAL_SCAN_DEFAULT="example.test $real_host_key"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: blank lines and comments are ignored"
    else
      _fail "host key: blank lines and comments are ignored"
    fi

    printf 'example.test %s\r\n' "$real_host_key" >"$real_known_hosts"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: CRLF records match Upterm parsing"
    else
      _fail "host key: CRLF records match Upterm parsing"
    fi

    for invalid_pattern in '|2|QUFBQQ==|QUFBQQ==' '|1|NOT!BASE64|QUFBQQ==' \
      '[other.test]junk]:22'; do
      printf 'example.test %s\n%s %s\n' \
        "$real_host_key" "$invalid_pattern" "$real_host_key" >"$real_known_hosts"
      if PATH="$real_host_bin:$PATH" \
        _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
        _fail "host key: malformed pattern grammar is rejected: $invalid_pattern"
      else
        _pass "host key: malformed pattern grammar is rejected: $invalid_pattern"
      fi
    done

    printf 'other.test %s\nexample.test %s\n' \
      "$real_ecdsa_key" "$real_host_key" >"$real_known_hosts"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: unsupported direct types for other hosts remain valid records"
    else
      _fail "host key: unsupported direct types for other hosts remain valid records"
    fi

    printf '@cert-authority example.test %s\n' "$real_ecdsa_key" >"$real_known_hosts"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: certificate-authority trust is rejected" 1 "$rc"
    _assert_contains "host key: CA rejection is actionable" \
      "certificate-authority verification is not supported" "$output"

    real_hashed_hosts="$real_key_dir/hashed-known-hosts"
    printf 'example.test %s\n' "$real_host_key" >"$real_hashed_hosts"
    "$REAL_SSH_KEYGEN" -q -H -f "$real_hashed_hosts" >/dev/null 2>&1
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_hashed_hosts" 2>/dev/null; then
      _pass "host key: valid hashed host records verify"
    else
      _fail "host key: valid hashed host records verify"
    fi

    printf '[example.test]:22 %s\n' "$real_host_key" >"$real_known_hosts"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: bracketed default-port records follow Upterm matching"
    else
      _fail "host key: bracketed default-port records follow Upterm matching"
    fi

    printf 'example.test:2222 %s\n' "$real_host_key" >"$real_known_hosts"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:2222" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: unbracketed nondefault-port records follow Upterm matching"
    else
      _fail "host key: unbracketed nondefault-port records follow Upterm matching"
    fi

    printf 'example.test %s\n' "$real_host_key" >"$real_known_hosts"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "EXAMPLE.TEST:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: hostname matching is case-sensitive like Upterm" 1 "$rc"
    _assert_contains "host key: case mismatch reports missing trust" \
      "no trusted host key entry" "$output"

    printf '*,!example.test %s\n' "$real_host_key" >"$real_known_hosts"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: a matching negated pattern overrides a wildcard" 1 "$rc"

    printf 'example.test* %s\n' "$real_host_key" >"$real_known_hosts"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: terminal star does not match an empty suffix like Upterm" 1 "$rc"
    _assert_contains "host key: terminal-star mismatch reports missing trust" \
      "no trusted host key entry" "$output"

    printf 'example* %s\n' "$real_host_key" >"$real_known_hosts"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: terminal star still matches a nonempty suffix like Upterm"
    else
      _fail "host key: terminal star still matches a nonempty suffix like Upterm"
    fi

    printf '@revoked [ignored-pattern %s\nexample.test %s\n' \
      "$real_old_host_key" "$real_host_key" >"$real_known_hosts"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: revoked host patterns are ignored like Upterm"
    else
      _fail "host key: revoked host patterns are ignored like Upterm"
    fi

    printf '[2001:db8::1]:22 %s\n' "$real_host_key" >"$real_known_hosts"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "[2001:db8::1]:22" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: bracketed default-port IPv6 records match"
    else
      _fail "host key: bracketed default-port IPv6 records match"
    fi

    printf '[2001:db8::1]:2222 %s\n' "$real_host_key" >"$real_known_hosts"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "[2001:db8::1]:2222" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: bracketed nondefault-port IPv6 records match"
    else
      _fail "host key: bracketed nondefault-port IPv6 records match"
    fi

    {
      printf '#'
      head -c 65534 /dev/zero | tr '\0' x
      printf '\nexample.test %s\n' "$real_host_key"
    } >"$real_known_hosts"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: maximum Upterm scanner line length is accepted"
    else
      _fail "host key: maximum Upterm scanner line length is accepted"
    fi

    {
      printf '#'
      head -c 65535 /dev/zero | tr '\0' x
      printf '\nexample.test %s\n' "$real_host_key"
    } >"$real_known_hosts"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: overlong comments fail before consumer launch" 1 "$rc"
    _assert_contains "host key: overlong line identifies its line" \
      "$real_known_hosts:1" "$output"

    {
      printf 'example.test %s\n' "$real_host_key"
      printf '@revoked\0 other.test %s\n' "$real_old_host_key"
    } >"$real_known_hosts"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: embedded NUL bytes fail before consumer launch" 1 "$rc"
    _assert_contains "host key: embedded NUL is actionable" \
      "contains a NUL byte" "$output"

    printf '@revoked example.test %s\nexample.test %s\n' \
      "$real_old_host_key" "$real_host_key" >"$real_known_hosts"
    REAL_SCAN_DEFAULT="example.test $real_host_key"
    REAL_SCAN_CERT=""
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: an unrelated revoked key does not revoke the host"
    else
      _fail "host key: an unrelated revoked key does not revoke the host"
    fi

    printf '@revoked other.test %s\r\nexample.test %s\r\n' \
      "$real_host_key" "$real_host_key" >"$real_known_hosts"
    REAL_SCAN_DEFAULT="example.test $real_host_key"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _fail "host key: Upterm-global revocation rejects the same key"
    else
      _pass "host key: Upterm-global revocation rejects the same key"
    fi

    printf '@revoked example.test %s\nexample.test %s\n' \
      "$real_host_key" "$real_host_key" >"$real_known_hosts"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _fail "host key: a presented revoked key is rejected"
    else
      _pass "host key: a presented revoked key is rejected"
    fi

    printf 'example.test %s\n@revoked other.test %s\n' \
      "$real_host_key" "$real_rsa_host_key" >"$real_known_hosts"
    REAL_SCAN_CERT=""
    REAL_SCAN_DEFAULT="example.test $real_host_key"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _pass "host key: an ED25519 pin ignores an unrelated revoked RSA key"
    else
      _fail "host key: an ED25519 pin ignores an unrelated revoked RSA key"
    fi

    printf 'example.test %s\n' "$real_rsa_host_key" >"$real_known_hosts"
    REAL_SCAN_DEFAULT="example.test $real_rsa_host_key"
    for rsa_mode in legacy-rsa rsa-sha2; do
      : >"$real_scan_log"
      set +e
      output=$(PATH="$real_host_bin:$PATH" \
        _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
      rc=$?
      set -e
      _assert_exit "host key: $rsa_mode direct trust is rejected" 1 "$rc"
      _assert_contains "host key: $rsa_mode rejection is actionable" \
        "only ssh-ed25519 can be verified before launch" "$output"
      _assert_not_contains "host key: $rsa_mode rejection starts no network probe" \
        "ssh-keyscan" "$(cat "$real_scan_log")"
    done

    printf '@cert-authority example.test ssh-ed25519 NOTBASE64\n' >"$real_known_hosts"
    REAL_SCAN_DEFAULT=""
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _fail "host key: a malformed certificate authority is rejected"
    else
      _pass "host key: a malformed certificate authority is rejected"
    fi

    printf '@cert-authority example.test %s\n' "$real_host_cert" >"$real_known_hosts"
    if PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>/dev/null; then
      _fail "host key: a certificate cannot be used as a certificate authority key"
    else
      _pass "host key: a certificate cannot be used as a certificate authority key"
    fi

    printf '@revoked other.test %s\n@cert-authority example.test %s\n' \
      "$real_old_host_key" "$real_host_cert" >"$real_known_hosts"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: unusable CA with unrelated revocation fails" 1 "$rc"
    _assert_contains "host key: unrelated revocation does not distort CA diagnostics" \
      "certificate-authority verification is not supported" "$output"

    printf '@cert-authority example.test %s\n' "$real_ca_key" >"$real_known_hosts"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: a parseable certificate authority is not partially verified" 1 "$rc"
    _assert_contains "host key: parseable CA rejection is actionable" \
      "certificate-authority verification is not supported" "$output"

    for subset_record in \
      "[other.test]:ssh $real_host_key" \
      "@other $real_host_key" \
      "other.test ssh-rsa ${real_host_key#* }"; do
      printf 'example.test %s\n%s\n' "$real_host_key" "$subset_record" >"$real_known_hosts"
      set +e
      output=$(PATH="$real_host_bin:$PATH" \
        _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
      rc=$?
      set -e
      _assert_exit "host key: Upterm-parseable records outside the DS subset fail closed" 1 "$rc"
      _assert_contains "host key: unsupported subset records are actionable" \
        "outside DS's supported known-hosts subset" "$output"
    done
    printf '\f# Upterm trims this comment\nexample.test %s\n' \
      "$real_host_key" >"$real_known_hosts"
    set +e
    output=$(PATH="$real_host_bin:$PATH" \
      _upterm_verify_known_host "example.test:22" "$real_known_hosts" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: non-subset comment whitespace fails closed" 1 "$rc"
    _assert_contains "host key: non-subset comment whitespace is actionable" \
      "outside DS's supported known-hosts subset" "$output"
  else
    _fail "host key: real ssh-keygen is available for integration coverage"
  fi

  HOST_KEY_LOG="$MOCK_BIN/host-key.log"
  export HOST_KEY_LOG MOCK_STORED_LINES MOCK_LIVE_LINES MOCK_CERT_LINES MOCK_CERT_STATUS
  export MOCK_LIVE_STATUS MOCK_KEY_PARSE_FAIL
  cat >"$MOCK_BIN/ssh-keygen" <<'MOCK'
#!/usr/bin/env bash
printf 'ssh-keygen %s\n' "$*" >>"$HOST_KEY_LOG"
if [[ "$1" == -lf && "$2" == - ]]; then
  [[ "${MOCK_KEY_PARSE_FAIL:-}" != 1 ]] || exit 1
  while IFS= read -r line; do
    [[ -n "$line" && "$line" != \#* ]] || continue
    printf '256 SHA256:%s fixture\n' "${line##* }"
  done
else
  exit 2
fi
MOCK
  cat >"$MOCK_BIN/ssh-keyscan" <<'MOCK'
#!/usr/bin/env bash
printf 'ssh-keyscan %s\n' "$*" >>"$HOST_KEY_LOG"
for arg; do
  if [[ "$arg" == "-c" ]]; then
    printf '%s\n' "$MOCK_CERT_LINES"
    exit "${MOCK_CERT_STATUS:-0}"
  fi
done
printf '%s\n' "$MOCK_LIVE_LINES"
exit "${MOCK_LIVE_STATUS:-0}"
MOCK
  chmod +x "$MOCK_BIN/ssh-keygen" "$MOCK_BIN/ssh-keyscan"

  known_hosts="$(_tmpdir)/known_hosts"
  _set_mock_stored_lines() {
    printf '%s\n' "$MOCK_STORED_LINES" >"$known_hosts"
  }
  MOCK_KEY_PARSE_FAIL=""
  MOCK_CERT_LINES=""
  MOCK_CERT_STATUS=0
  MOCK_LIVE_STATUS=0

  : >"$HOST_KEY_LOG"
  MOCK_STORED_LINES=$'other.test ssh-rsa OLD\nexample.test ssh-ed25519 PINNED'
  _set_mock_stored_lines
  MOCK_LIVE_LINES='example.test ssh-ed25519 PINNED'
  if _upterm_verify_known_host "example.test:22" "$known_hosts"; then
    _pass "host key: the selected ED25519 fingerprint verifies"
  else
    _fail "host key: the selected ED25519 fingerprint verifies"
  fi

  MOCK_STORED_LINES=$'@revoked example.test ecdsa-sha2-nistp256 REVOKED\nexample.test ssh-ed25519 CURRENT'
  _set_mock_stored_lines
  MOCK_LIVE_LINES='example.test ssh-ed25519 CURRENT'
  if _upterm_verify_known_host "example.test:22" "$known_hosts" 2>/dev/null; then
    _pass "host key: a revoked key sorting first does not reject a distinct current pin"
  else
    _fail "host key: a revoked key sorting first does not reject a distinct current pin"
  fi

  MOCK_STORED_LINES=$'example.test ssh-ed25519 CURRENT\n@revoked example.test ssh-rsa REVOKED'
  _set_mock_stored_lines
  MOCK_LIVE_LINES='example.test ssh-ed25519 CURRENT'
  if _upterm_verify_known_host "example.test:22" "$known_hosts" 2>/dev/null; then
    _pass "host key: a revoked key sorting last does not reject a distinct current pin"
  else
    _fail "host key: a revoked key sorting last does not reject a distinct current pin"
  fi

  MOCK_STORED_LINES=$'example.test ssh-ed25519 OVERLAP\n@revoked example.test ssh-ed25519 OVERLAP'
  _set_mock_stored_lines
  MOCK_LIVE_LINES='example.test ssh-ed25519 OVERLAP'
  set +e
  output=$(_upterm_verify_known_host "example.test:22" "$known_hosts" 2>&1)
  rc=$?
  set -e
  _assert_exit "host key: a pin that is also revoked cannot verify" 1 "$rc"
  _assert_contains "host key: an overlapping revoked pin is actionable" "is revoked" "$output"

  : >"$HOST_KEY_LOG"
  MOCK_STORED_LINES='example.test ssh-ed25519 PINNED'
  _set_mock_stored_lines
  MOCK_LIVE_LINES='example.test ssh-ed25519 ATTACKER'
  before=$(cat "$known_hosts")
  set +e
  output=$(_upterm_verify_known_host "example.test:22" "$known_hosts" 2>&1)
  rc=$?
  set -e
  _assert_exit "host key: mismatch fails closed" 1 "$rc"
  _assert_contains "host key: mismatch is actionable" "do not match" "$output"
  _assert_eq "host key: mismatch never rewrites trust" "$before" "$(cat "$known_hosts")"

  MOCK_LIVE_LINES=$'example.test ssh-ed25519 PINNED\nexample.test ssh-ed25519 SECOND'
  set +e
  output=$(_upterm_verify_known_host "example.test:22" "$known_hosts" 2>&1)
  rc=$?
  set -e
  _assert_exit "host key: ambiguous selected-algorithm keys fail closed" 1 "$rc"
  _assert_contains "host key: ambiguous selected keys are actionable" \
    "multiple host keys" "$output"

  MOCK_LIVE_LINES='malformed-scan-output'
  set +e
  output=$(_upterm_verify_known_host "example.test:22" "$known_hosts" 2>&1)
  rc=$?
  set -e
  _assert_exit "host key: malformed scan output fails closed" 1 "$rc"
  _assert_contains "host key: malformed scan output is actionable" \
    "could not parse the scanned host keys" "$output"

  MOCK_STORED_LINES=""
  _set_mock_stored_lines
  MOCK_LIVE_LINES='example.test ssh-ed25519 PINNED'
  set +e
  output=$(_upterm_verify_known_host "example.test:22" "$known_hosts" 2>&1)
  rc=$?
  set -e
  _assert_exit "host key: missing trust entry fails closed" 1 "$rc"
  _assert_contains "host key: missing trust entry is actionable" "no trusted host key entry" "$output"

  MOCK_STORED_LINES='@revoked example.test ssh-ed25519 PINNED'
  _set_mock_stored_lines
  set +e
  output=$(_upterm_verify_known_host "example.test:22" "$known_hosts" 2>&1)
  rc=$?
  set -e
  _assert_exit "host key: revoked trust entry fails closed" 1 "$rc"
  _assert_contains "host key: revoked-only trust is reported as unavailable" \
    "no trusted host key entry" "$output"

  : >"$HOST_KEY_LOG"
  MOCK_STORED_LINES='@cert-authority example.test ssh-ed25519 CAKEY'
  _set_mock_stored_lines
  MOCK_LIVE_LINES=''
  set +e
  output=$(_upterm_verify_known_host "example.test:22" "$known_hosts" 2>&1)
  rc=$?
  set -e
  _assert_exit "host key: configured certificate authority is rejected" 1 "$rc"
  _assert_contains "host key: configured CA rejection is actionable" \
    "certificate-authority verification is not supported" "$output"
  _assert_not_contains "host key: rejected CA does not start a network probe" \
    "ssh-keyscan" "$(cat "$HOST_KEY_LOG")"

  : >"$HOST_KEY_LOG"
  MOCK_STORED_LINES=$'@cert-authority other.test ssh-ed25519 CAKEY\nexample.test ssh-ed25519 PINNED'
  _set_mock_stored_lines
  MOCK_LIVE_LINES='example.test ssh-ed25519 PINNED'
  if _upterm_verify_known_host "example.test:22" "$known_hosts" 2>/dev/null; then
    _pass "host key: an unrelated certificate authority preserves direct trust"
  else
    _fail "host key: an unrelated certificate authority preserves direct trust"
  fi

  : >"$HOST_KEY_LOG"
  MOCK_STORED_LINES=$'@cert-authority example.test ssh-ed25519 CAKEY\nexample.test ssh-ed25519 PINNED'
  _set_mock_stored_lines
  MOCK_LIVE_LINES='example.test ssh-ed25519 PINNED'
  set +e
  output=$(_upterm_verify_known_host "example.test:22" "$known_hosts" 2>&1)
  rc=$?
  set -e
  _assert_exit "host key: mixed CA and direct trust is rejected" 1 "$rc"
  _assert_contains "host key: mixed CA rejection is actionable" \
    "certificate-authority verification is not supported" "$output"
  _assert_not_contains "host key: mixed CA rejection starts no network probe" \
    "ssh-keyscan" "$(cat "$HOST_KEY_LOG")"

  : >"$HOST_KEY_LOG"
  MOCK_STORED_LINES='[example.test]:2222 ssh-ed25519 PINNED'
  _set_mock_stored_lines
  MOCK_LIVE_LINES='[example.test]:2222 ssh-ed25519 PINNED'
  if _upterm_verify_known_host "example.test:2222" "$known_hosts" 2>/dev/null; then
    _pass "host key: bracketed nondefault port matches without OpenSSH lookup semantics"
  else
    _fail "host key: bracketed nondefault port matches without OpenSSH lookup semantics"
  fi

  : >"$HOST_KEY_LOG"
  MOCK_STORED_LINES='example.test ssh-ed25519 PINNED'
  _set_mock_stored_lines
  MOCK_LIVE_LINES=''
  set +e
  output=$(_upterm_verify_known_host "example.test:22" "$known_hosts" 2>&1)
  rc=$?
  set -e
  _assert_exit "host key: unreachable scan fails closed" 1 "$rc"
  _assert_contains "host key: unreachable scan is actionable" "could not scan" "$output"

  MOCK_CERT_STATUS=2
  MOCK_LIVE_LINES='example.test ssh-ed25519 PINNED'
  set +e
  output=$(_upterm_verify_known_host "example.test:22" "$known_hosts" 2>&1)
  rc=$?
  set -e
  MOCK_CERT_STATUS=0
  _assert_exit "host key: certificate probe operational failures fail closed" 1 "$rc"
  _assert_contains "host key: certificate probe failure is actionable" \
    "ssh-keyscan failed while probing certificate" "$output"

  MOCK_STORED_LINES='example.test ssh-ed25519 PINNED'
  _set_mock_stored_lines
  MOCK_LIVE_LINES='example.test ssh-ed25519 PINNED'
  MOCK_KEY_PARSE_FAIL=1
  set +e
  output=$(_upterm_verify_known_host "example.test:22" "$known_hosts" 2>&1)
  rc=$?
  set -e
  MOCK_KEY_PARSE_FAIL=""
  _assert_exit "host key: key parse failure fails closed" 1 "$rc"
  _assert_contains "host key: key parse failure is actionable" "malformed known-hosts key" "$output"
  unset -f _set_mock_stored_lines

  parsed_host=""
  parsed_port=""
  _upterm_parse_server '[2001:db8::1]:2200' parsed_host parsed_port
  _assert_eq "host key: bracketed IPv6 host is parsed" "2001:db8::1" "$parsed_host"
  _assert_eq "host key: bracketed IPv6 port is parsed" "2200" "$parsed_port"
  for valid_server in '[::]:22' '[::1]:22' '[1::]:22' \
    '[2001:db8:0:1:1:1:1:1]:22' '[::ffff:192.0.2.1]:22'; do
    if _upterm_parse_server "$valid_server" parsed_host parsed_port; then
      _pass "host key: valid IPv6 literal is accepted: $valid_server"
    else
      _fail "host key: valid IPv6 literal is accepted: $valid_server"
    fi
  done
  if _upterm_parse_server '2001:db8::1' parsed_host parsed_port; then
    _fail "host key: ambiguous unbracketed IPv6 is rejected"
  else
    _pass "host key: ambiguous unbracketed IPv6 is rejected"
  fi
  _upterm_parse_server 'example.test:00022' parsed_host parsed_port
  _assert_eq "host key: leading-zero port is normalized" "22" "$parsed_port"
  _upterm_parse_server 'xn--example.test:22' parsed_host parsed_port
  _assert_eq "host key: punycode-style server names are accepted" "xn--example.test" "$parsed_host"
  REPLY=preserved
  _upterm_parse_server '[::1]:22' parsed_host parsed_port
  _assert_eq "host key: IPv6 parsing preserves the caller's REPLY" "preserved" "$REPLY"
  for invalid_server in 'example.test:0' 'example.test:65536' \
    'example.test:999999999999999999999999999999' 'example.test:not-a-port' \
    'bad host:22' '-option:22' 'user@example.test:22' 'example.test/path:22' \
    'example.test?query:22' 'example.test#fragment:22' 'example%2etest:22' \
    'foo[bar]:22' 'foo]bar:22' 'foo\bar:22' 'foo"bar:22' 'foo<bar:22' \
    'foo>bar:22' 'foo^bar:22' 'foo`bar:22' 'foo{bar:22' 'foo|bar:22' \
    'foo}bar:22' '[example.test]:22' '[not:ipv6]:22' '[2001:db8:::1]:22' \
    '[::ffff:192.0.002.1]:22' 'café.test:22'; do
    if _upterm_parse_server "$invalid_server" parsed_host parsed_port; then
      _fail "host key: invalid server is rejected: $invalid_server"
    else
      _pass "host key: invalid server is rejected: $invalid_server"
    fi
  done
  for invalid_server in $'bad\001host:22' $'bad\177host:22' $'bad\302\205host:22'; do
    if _upterm_parse_server "$invalid_server" parsed_host parsed_port; then
      _fail "host key: non-printable authority bytes are rejected"
    else
      _pass "host key: non-printable authority bytes are rejected"
    fi
  done

  real_process_identity=""
  _upterm_process_identity "$$" real_process_identity
  if _upterm_pid_matches_identity "$$" "$real_process_identity"; then
    _pass "host key: process identity matches the live local shell"
  else
    _fail "host key: process identity matches the live local shell"
  fi
  mock_ps_output='Wed Jul  3 09:08:07 2024    '
  mock_ps_called="$(_tmpdir)/mock-ps-called"
  # shellcheck disable=SC2329 # process identity invokes this BSD-ps test double.
  ps() {
    : >"$mock_ps_called"
    builtin printf '%s\n' "$mock_ps_output"
  }
  LC_ALL=POSIX
  bsd_process_identity=""
  _upterm_process_identity 42 bsd_process_identity
  expected_bsd_identity=$(builtin printf '%s' 'Wed Jul  3 09:08:07 2024' | od -An -tx1 | tr -d '[:space:]')
  _assert_eq "host key: padded BSD ps start time has deterministic identity" \
    "$expected_bsd_identity" "$bsd_process_identity"
  _assert_eq "host key: process identity preserves caller locale" "POSIX" "$LC_ALL"
  rm -f "$mock_ps_called"
  if _upterm_process_identity not-a-pid ignored_identity; then
    _fail "host key: process identity rejects nonnumeric PID before ps"
  else
    _pass "host key: process identity rejects nonnumeric PID before ps"
  fi
  _assert_file_missing "host key: invalid PID never invokes ps" "$mock_ps_called"
  for mock_ps_output in '' $'Wed Jul  3 09:08:07 2024\nThu Jul  4 09:08:07 2024' \
    'Jul 3 09:08:07 2024' 'Wed Jul xx 09:08:07 2024'; do
    set +e
    _upterm_process_identity 42 ignored_identity
    malformed_identity_rc=$?
    set -e
    _assert_exit "host key: malformed ps identity is an unknown probe" \
      2 "$malformed_identity_rc"
  done
  unset -f ps
  unset LC_ALL

  identity_locale_dir=$(_tmpdir)
  identity_locale_marker="$identity_locale_dir/locale"
  identity_locale_real_ps=$(type -P ps)
  cat >"$identity_locale_dir/ps" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "${LC_ALL-unset}" >"$DS_TEST_PS_LOCALE_MARKER"
exec "$DS_TEST_REAL_PS" "$@"
MOCK
  chmod +x "$identity_locale_dir/ps"
  LC_ALL=POSIX
  export -n LC_ALL
  # shellcheck disable=SC2034 # The helper writes this caller-owned result.
  locale_identity=""
  PATH="$identity_locale_dir:$PATH" \
    DS_TEST_PS_LOCALE_MARKER="$identity_locale_marker" \
    DS_TEST_REAL_PS="$identity_locale_real_ps" \
    _upterm_process_identity "$$" locale_identity
  _assert_file_content "host key: external ps always receives the C locale" \
    "C" "$identity_locale_marker"
  _assert_eq "host key: explicit ps locale preserves the caller variable" \
    "POSIX" "$LC_ALL"
  unset LC_ALL

  identity_failure_dir=$(_tmpdir)
  identity_failure_real_ps=$(type -P ps)
  cat >"$identity_failure_dir/ps" <<'MOCK'
#!/usr/bin/env bash
for argument; do
  if [[ "$argument" == "$DS_TEST_PS_FAILURE_PID" ]]; then
    exit 72
  fi
done
exec "$DS_TEST_REAL_PS" "$@"
MOCK
  chmod +x "$identity_failure_dir/ps"
  set +e
  PATH="$identity_failure_dir:$PATH" \
    DS_TEST_PS_FAILURE_PID="$$" DS_TEST_REAL_PS="$identity_failure_real_ps" \
    _upterm_process_identity "$$" ignored_identity
  identity_failure_rc=$?
  set -e
  _assert_exit "host key: live PID ps failure is an unknown probe" \
    2 "$identity_failure_rc"

  # A `ps` without -q, and a -q that knows nothing, leave the answer to -p.
  lookup_dir=$(_tmpdir)
  lookup_log="$lookup_dir/log"
  cat >"$lookup_dir/ps" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DS_TEST_PS_LOG"
if [[ " $* " == *" -q "* ]]; then
  [[ "$DS_TEST_PS_QUICK" == 1 ]] || exit 1
fi
printf '%s\n' 'Wed Jul  3 09:08:07 2024'
MOCK
  chmod +x "$lookup_dir/ps"
  # lookup OSTYPE QUICK: sets lookup_forms to the forms of ps that ran.
  lookup() {
    : >"$lookup_log"
    # shellcheck disable=SC2034 # The helper writes this caller-owned result.
    lookup_identity=""
    OSTYPE="$1" PATH="$lookup_dir:$PATH" DS_TEST_PS_LOG="$lookup_log" DS_TEST_PS_QUICK="$2" \
      _upterm_process_identity 42 lookup_identity
    _assert_eq "process lookup: $1, quick form $2: same identity" \
      "$expected_bsd_identity" "$lookup_identity"
    lookup_forms=$(sed 's/.* -\([qp]\) 42$/\1/' "$lookup_log" | tr -d '\n')
  }
  lookup linux-gnu 1
  _assert_eq "process lookup: Linux reads the one process only" q "$lookup_forms"
  lookup linux-musl 0
  _assert_eq "process lookup: a ps without -q falls back" qp "$lookup_forms"
  lookup darwin25 1
  _assert_eq "process lookup: other systems use -p" p "$lookup_forms"

  supervisor_race_dir=$(_tmpdir)
  supervisor_race_child_file="$supervisor_race_dir/child"
  bash -c 'sleep 30 & printf "%s\n" "$!" >"$1"; wait' \
    bash "$supervisor_race_child_file" &
  supervisor_race_root=$!
  _track_test_pid "$supervisor_race_root"
  for ((supervisor_race_attempt = 0; supervisor_race_attempt < 500; supervisor_race_attempt++)); do
    [[ -s "$supervisor_race_child_file" ]] && break
    sleep 0.01
  done
  supervisor_race_child=$(<"$supervisor_race_child_file")
  supervisor_race_identity=""
  _upterm_process_identity "$supervisor_race_child" supervisor_race_identity
  supervisor_race_real_ps=$(type -P ps)
  # shellcheck disable=SC2329 # Supervisor command inspection invokes this race double.
  ps() {
    local argument command_probe=0
    for argument; do
      [[ "$argument" != command= ]] || command_probe=1
    done
    if ((command_probe)); then
      command kill -KILL "$supervisor_race_child" 2>/dev/null || true
      for ((supervisor_race_attempt = 0; supervisor_race_attempt < 500; supervisor_race_attempt++)); do
        command kill -0 "$supervisor_race_child" 2>/dev/null || break
        sleep 0.01
      done
      return 72
    fi
    "$supervisor_race_real_ps" "$@"
  }
  set +e
  _upterm_supervisor_matches \
    "$supervisor_race_child" "$supervisor_race_identity" \
    33333333333333333333333333333333
  supervisor_race_rc=$?
  set -e
  unset -f ps
  wait "$supervisor_race_root" 2>/dev/null || true
  _assert_exit "host key: supervisor exit during command inspection is confirmed absent" \
    1 "$supervisor_race_rc"

  rm -f "$MOCK_BIN/ssh-keygen" "$MOCK_BIN/ssh-keyscan"

  # Verification must run before any detached process or state is created.
  lifecycle_dir=$(_tmpdir)
  lifecycle_pid="$lifecycle_dir/upterm.pid"
  lifecycle_info="$lifecycle_dir/share-info"
  lifecycle_snapshot_base="$(_state_file_prefix).upterm.known_hosts"
  lifecycle_snapshot_owner="${lifecycle_snapshot_base}.owner"
  lifecycle_snapshot="$lifecycle_snapshot_base"
  DS_UPTERM_HOST="example.test:22"
  DS_UPTERM_KNOWN_HOSTS="$lifecycle_dir/missing-known-hosts"
  DS_UPTERM_PRIVATE_KEY="$TEST_HOME/.ssh/test_upterm_key"
  DS_UPTERM_PID_FILE="$lifecycle_pid"
  DS_SHARE_INFO_FILE="$lifecycle_info"
  DS_UPTERM_GITHUB_USER="testuser"
  DS_UPTERM_AUTHORIZED_KEYS=""
  DS_UPTERM_SHARE_TTL="0"
  rm -f "$(_upterm_session_file)" "$(_upterm_admin_file)" "$(_upterm_log_file)"
  _reset_tmux_log
  set +e
  output=$(_share_start "verification-failure" 2>&1)
  rc=$?
  set -e
  _assert_exit "host key: share start propagates verification failure" 1 "$rc"
  _assert_contains "host key: share start reaches trust verification" \
    "known-hosts source must be a readable non-symlink regular file" "$output"
  _assert_not_contains "host key: verification failure never invokes Upterm" \
    "upterm host" "$(_tmux_log)"
  _assert_file_missing "host key: verification failure creates no pid file" "$lifecycle_pid"
  _assert_file_missing "host key: verification failure creates no session file" \
    "$(_upterm_session_file)"
  _assert_file_missing "host key: verification failure creates no admin file" \
    "$(_upterm_admin_file)"
  _assert_file_missing "host key: verification failure creates no log file" \
    "$(_upterm_log_file)"
  _assert_file_missing "host key: verification failure creates no share info" "$lifecycle_info"
  _assert_file_missing "host key: verification failure removes its trust snapshot" \
    "$lifecycle_snapshot"

  # Two reclaimers can both prove the same owner dead before either unlinks it.
  # Hold the second reclaimer at that boundary, let the first publish a live
  # successor, and verify the delayed removal is generation-specific rather
  # than path-specific. This is deliberately process-level: a sequential mock
  # cannot expose the check/unlink interleaving that corrupted the lock.
  operation_reclaim_lock=$(_upterm_operation_lock_dir)
  operation_reclaim_stale_token=11111111111111111111111111111111
  operation_reclaim_a_token=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  operation_reclaim_b_token=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  operation_reclaim_b_ready="$lifecycle_dir/operation-reclaim-b-ready"
  operation_reclaim_b_resume="$lifecycle_dir/operation-reclaim-b-resume"
  operation_reclaim_b_done="$lifecycle_dir/operation-reclaim-b-done"
  operation_reclaim_a_ready="$lifecycle_dir/operation-reclaim-a-ready"
  operation_reclaim_inspected="$lifecycle_dir/operation-reclaim-inspected"
  operation_reclaim_a_result="$lifecycle_dir/operation-reclaim-a-result"
  operation_reclaim_b_result="$lifecycle_dir/operation-reclaim-b-result"
  operation_reclaim_real_rm=$(type -P rm)
  # Operation-owner filenames are an internal storage detail. Locating the one
  # regular owner lets this regression test cover both the legacy fixed name
  # and a generation-specific representation without prescribing the fix.
  _test_operation_lock_owner_file() {
    local lock_dir="$1" target="$2" candidate found=""
    for candidate in "$lock_dir/owner" "$lock_dir"/owner.*; do
      [[ -f "$candidate" && ! -L "$candidate" ]] || continue
      [[ -z "$found" ]] || return 1
      found="$candidate"
    done
    [[ -n "$found" ]] || return 1
    printf -v "$target" '%s' "$found"
  }
  _test_operation_wait_for_marker() {
    local path="$1" attempt
    for ((attempt = 0; attempt < 500; attempt++)); do
      [[ -e "$path" ]] && return 0
      sleep 0.01
    done
    return 1
  }

  (
    # shellcheck disable=SC2329 # production acquisition invokes this token double.
    _upterm_snapshot_token() {
      printf '%s\n' "$operation_reclaim_stale_token"
    }
    operation_reclaim_token=""
    _upterm_acquire_operation_lock operation_reclaim_token
    printf '%s\n' "$operation_reclaim_token"
  ) >"$lifecycle_dir/operation-reclaim-stale-result"
  _assert_file_content "host key: stale-operation fixture publishes its generation" \
    "$operation_reclaim_stale_token" \
    "$lifecycle_dir/operation-reclaim-stale-result"

  (
    # shellcheck disable=SC2329 # production acquisition invokes this token double.
    _upterm_snapshot_token() {
      printf '%s\n' "$operation_reclaim_b_token"
    }
    operation_reclaim_paused=0
    # shellcheck disable=SC2329 # stale recovery invokes this exact unlink barrier.
    rm() {
      local argument owner_unlink=0
      for argument; do
        [[ "$argument" == "$operation_reclaim_lock"/owner* ]] && owner_unlink=1
      done
      if ((operation_reclaim_paused == 0 && owner_unlink)); then
        operation_reclaim_paused=1
        : >"$operation_reclaim_b_ready"
        _test_operation_wait_for_marker "$operation_reclaim_b_resume" || return 1
      fi
      "$operation_reclaim_real_rm" "$@"
    }
    operation_reclaim_token=""
    set +e
    _upterm_acquire_operation_lock operation_reclaim_token \
      >"$lifecycle_dir/operation-reclaim-b-output" 2>&1
    operation_reclaim_rc=$?
    set -e
    printf '%s|%s\n' "$operation_reclaim_rc" "$operation_reclaim_token" \
      >"$operation_reclaim_b_result"
    : >"$operation_reclaim_b_done"
  ) &
  operation_reclaim_b_job=$!
  _track_test_pid "$operation_reclaim_b_job"
  for ((operation_reclaim_attempt = 0; operation_reclaim_attempt < 500; operation_reclaim_attempt++)); do
    [[ -e "$operation_reclaim_b_ready" ]] && break
    kill -0 "$operation_reclaim_b_job" 2>/dev/null || break
    sleep 0.01
  done
  _assert_file_exists "host key: delayed reclaimer reaches the stale unlink boundary" \
    "$operation_reclaim_b_ready"

  (
    # shellcheck disable=SC2329 # production acquisition invokes this token double.
    _upterm_snapshot_token() {
      printf '%s\n' "$operation_reclaim_a_token"
    }
    operation_reclaim_token=""
    set +e
    _upterm_acquire_operation_lock operation_reclaim_token \
      >"$lifecycle_dir/operation-reclaim-a-output" 2>&1
    operation_reclaim_acquire_rc=$?
    set -e
    if ((operation_reclaim_acquire_rc == 0)); then
      : >"$operation_reclaim_a_ready"
      if _test_operation_wait_for_marker "$operation_reclaim_b_done" &&
        _test_operation_wait_for_marker "$operation_reclaim_inspected"; then
        set +e
        _upterm_release_operation_lock "$operation_reclaim_token" \
          >>"$lifecycle_dir/operation-reclaim-a-output" 2>&1
        operation_reclaim_release_rc=$?
        set -e
      else
        operation_reclaim_release_rc=98
      fi
    else
      operation_reclaim_release_rc=99
      : >"$operation_reclaim_a_ready"
    fi
    printf '%s|%s|%s\n' \
      "$operation_reclaim_acquire_rc" "$operation_reclaim_release_rc" \
      "$operation_reclaim_token" >"$operation_reclaim_a_result"
  ) &
  operation_reclaim_a_job=$!
  _track_test_pid "$operation_reclaim_a_job"
  for ((operation_reclaim_attempt = 0; operation_reclaim_attempt < 500; operation_reclaim_attempt++)); do
    [[ -e "$operation_reclaim_a_ready" ]] && break
    kill -0 "$operation_reclaim_a_job" 2>/dev/null || break
    sleep 0.01
  done
  _assert_file_exists "host key: first stale reclaimer publishes a successor" \
    "$operation_reclaim_a_ready"

  : >"$operation_reclaim_b_resume"
  for ((operation_reclaim_attempt = 0; operation_reclaim_attempt < 500; operation_reclaim_attempt++)); do
    [[ -e "$operation_reclaim_b_done" ]] && break
    kill -0 "$operation_reclaim_b_job" 2>/dev/null || break
    sleep 0.01
  done
  _assert_file_exists "host key: delayed stale reclaimer completes" \
    "$operation_reclaim_b_done"
  operation_reclaim_owner_file=""
  operation_reclaim_owner_token=""
  if _test_operation_lock_owner_file \
    "$operation_reclaim_lock" operation_reclaim_owner_file &&
    _upterm_read_operation_lock "$operation_reclaim_owner_file"; then
    operation_reclaim_owner_token=$_UPTERM_LOCK_TOKEN
  fi
  : >"$operation_reclaim_inspected"
  wait "$operation_reclaim_a_job"
  wait "$operation_reclaim_b_job"
  _assert_file_content "host key: delayed stale reclaimer observes the live lock" \
    "2|" "$operation_reclaim_b_result"
  _assert_eq "host key: delayed stale reclaimer preserves the successor generation" \
    "$operation_reclaim_a_token" "$operation_reclaim_owner_token"
  _assert_file_content "host key: preserved successor releases its own lock" \
    "0|0|$operation_reclaim_a_token" "$operation_reclaim_a_result"
  unset -f _test_operation_lock_owner_file _test_operation_wait_for_marker
  command rm -rf "$operation_reclaim_lock"

  # A generation can turn over after discovery but before its file is opened.
  # Simulate that exact observation window without a timing race: the first
  # lookup returns the disappeared path after publishing a valid live
  # successor, and the bounded retry must classify the successor as busy.
  operation_turnover_old_token=33333333333333333333333333333333
  operation_turnover_new_token=44444444444444444444444444444444
  operation_turnover_pid=""
  operation_turnover_identity=""
  _upterm_current_pid operation_turnover_pid
  _upterm_process_identity "$operation_turnover_pid" operation_turnover_identity
  mkdir "$operation_reclaim_lock"
  operation_turnover_old_file="$operation_reclaim_lock/owner.$operation_turnover_old_token"
  operation_turnover_new_file="$operation_reclaim_lock/owner.$operation_turnover_new_token"
  printf 'version=1\npid=%s\nidentity=%s\ntoken=%s\n' \
    "$operation_turnover_pid" "$operation_turnover_identity" \
    "$operation_turnover_old_token" >"$operation_turnover_old_file"
  set +e
  (
    operation_turnover_lookup=0
    # shellcheck disable=SC2329 # acquisition invokes this turnover boundary.
    _upterm_operation_lock_file() {
      local target="$2"
      [[ "$target" == lock_file ]] || return 1
      operation_turnover_lookup=$((operation_turnover_lookup + 1))
      if ((operation_turnover_lookup == 1)); then
        command rm "$operation_turnover_old_file"
        printf 'version=1\npid=%s\nidentity=%s\ntoken=%s\n' \
          "$operation_turnover_pid" "$operation_turnover_identity" \
          "$operation_turnover_new_token" >"$operation_turnover_new_file"
        # shellcheck disable=SC2034 # returns through the caller's local via dynamic scope.
        lock_file="$operation_turnover_old_file"
      else
        # shellcheck disable=SC2034 # returns through the caller's local via dynamic scope.
        lock_file="$operation_turnover_new_file"
      fi
    }
    _upterm_acquire_operation_lock ignored_operation_token
  ) >"$lifecycle_dir/operation-turnover-output" 2>&1
  operation_turnover_rc=$?
  set -e
  _assert_exit "host key: owner turnover before read is ordinary contention" \
    2 "$operation_turnover_rc"
  _assert_file_exists "host key: owner turnover preserves the live successor" \
    "$operation_turnover_new_file"
  command rm -rf "$operation_reclaim_lock"

  # The lock pathname itself is trusted state, not ordinary contention. A file
  # or symlink there must fail closed and remain intact; otherwise a planted
  # path can hide malformed state behind the normal "busy" result or redirect
  # owner discovery outside the private state directory.
  printf '%s\n' 'not a lock directory' >"$operation_reclaim_lock"
  set +e
  malformed_operation_output=$(
    _upterm_acquire_operation_lock ignored_operation_token 2>&1
  )
  malformed_operation_rc=$?
  set -e
  _assert_exit "host key: non-directory operation lock fails closed" \
    1 "$malformed_operation_rc"
  _assert_contains "host key: non-directory operation lock is actionable" \
    "malformed Upterm lifecycle operation lock" "$malformed_operation_output"
  _assert_file_content "host key: non-directory operation lock is retained" \
    "not a lock directory" "$operation_reclaim_lock"
  command rm "$operation_reclaim_lock"

  operation_reclaim_symlink_target="$lifecycle_dir/operation-lock-target"
  mkdir "$operation_reclaim_symlink_target"
  ln -s "$operation_reclaim_symlink_target" "$operation_reclaim_lock"
  set +e
  malformed_operation_output=$(
    _upterm_acquire_operation_lock ignored_operation_token 2>&1
  )
  malformed_operation_rc=$?
  set -e
  _assert_exit "host key: symlink operation lock fails closed" \
    1 "$malformed_operation_rc"
  _assert_contains "host key: symlink operation lock is actionable" \
    "malformed Upterm lifecycle operation lock" "$malformed_operation_output"
  _assert_eq "host key: symlink operation lock is retained" \
    "$operation_reclaim_symlink_target" "$(readlink "$operation_reclaim_lock")"
  command rm "$operation_reclaim_lock"
  rmdir "$operation_reclaim_symlink_target"

  # A live fixed-name owner from an older ds remains a valid busy signal, but a
  # dead one has no generation-specific pathname that can be removed safely.
  # Fail closed instead of making rolling upgrades reintroduce the race.
  legacy_operation_token=22222222222222222222222222222222
  sleep 30 &
  legacy_operation_pid=$!
  _track_test_pid "$legacy_operation_pid"
  legacy_operation_identity=""
  _upterm_process_identity "$legacy_operation_pid" legacy_operation_identity
  kill "$legacy_operation_pid" 2>/dev/null || true
  wait "$legacy_operation_pid" 2>/dev/null || true
  mkdir "$operation_reclaim_lock"
  printf 'version=1\npid=%s\nidentity=%s\ntoken=%s\n' \
    "$legacy_operation_pid" "$legacy_operation_identity" \
    "$legacy_operation_token" >"$operation_reclaim_lock/owner"
  set +e
  legacy_operation_output=$(
    _upterm_acquire_operation_lock ignored_operation_token 2>&1
  )
  legacy_operation_rc=$?
  set -e
  _assert_exit "host key: stale legacy operation ownership fails closed" \
    1 "$legacy_operation_rc"
  _assert_contains "host key: stale legacy operation ownership explains recovery" \
    "cannot be recovered safely" "$legacy_operation_output"
  _assert_file_exists "host key: stale legacy operation ownership is retained" \
    "$operation_reclaim_lock/owner"
  command rm -rf "$operation_reclaim_lock"

  unknown_probe_pid_file="$lifecycle_dir/unknown-probe-pid"
  sleep 30 &
  unknown_probe_pid=$!
  _track_test_pid "$unknown_probe_pid"
  printf '%s\n' "$unknown_probe_pid" >"$unknown_probe_pid_file"
  unknown_probe_identity=000000000000000000000000000000000000000000000000
  unknown_probe_token=$(_upterm_snapshot_token)
  unknown_probe_snapshot=$(_upterm_known_hosts_snapshot_file "$unknown_probe_token")
  unknown_probe_control=$(_upterm_control_dir "$unknown_probe_token")
  unknown_probe_lock=$(_upterm_operation_lock_dir)
  mkdir "$unknown_probe_lock"
  printf 'version=1\npid=%s\nidentity=%s\ntoken=%s\n' \
    "$unknown_probe_pid" "$unknown_probe_identity" "$unknown_probe_token" \
    >"$unknown_probe_lock/owner"
  set +e
  PATH="$identity_failure_dir:$PATH" \
    DS_TEST_PS_FAILURE_PID="$unknown_probe_pid" \
    DS_TEST_REAL_PS="$identity_failure_real_ps" \
    _upterm_acquire_operation_lock ignored_operation_token \
    >"$lifecycle_dir/unknown-lock-output" 2>&1
  unknown_lock_rc=$?
  set -e
  _assert_exit "host key: unknown lock-owner identity blocks recovery" \
    1 "$unknown_lock_rc"
  _assert_file_exists "host key: unknown lock-owner identity retains the lock" \
    "$unknown_probe_lock/owner"
  rm -rf "$unknown_probe_lock"

  printf 'unknown-probe\n' >"$unknown_probe_snapshot"
  printf 'version=2\nphase=starting\npid=%s\nidentity=%s\ntoken=%s\nsnapshot=%s\n' \
    "$unknown_probe_pid" "$unknown_probe_identity" "$unknown_probe_token" \
    "${unknown_probe_snapshot##*/}" >"$lifecycle_snapshot_owner"
  mkdir "$unknown_probe_control"
  set +e
  PATH="$identity_failure_dir:$PATH" \
    DS_TEST_PS_FAILURE_PID="$unknown_probe_pid" \
    DS_TEST_REAL_PS="$identity_failure_real_ps" \
    _upterm_request_supervisor_stop \
    "$unknown_probe_pid" "$unknown_probe_identity" "$unknown_probe_token" \
    >"$lifecycle_dir/unknown-stop-output" 2>&1
  unknown_stop_rc=$?
  set -e
  _assert_exit "host key: unknown stop-owner identity fails closed" \
    1 "$unknown_stop_rc"
  _assert_file_exists "host key: unknown stop-owner identity retains ownership" \
    "$lifecycle_snapshot_owner"
  set +e
  PATH="$identity_failure_dir:$PATH" \
    DS_TEST_PS_FAILURE_PID="$unknown_probe_pid" \
    DS_TEST_REAL_PS="$identity_failure_real_ps" \
    _upterm_reconcile_snapshot_owner \
    >"$lifecycle_dir/unknown-reconcile-output" 2>&1
  unknown_reconcile_rc=$?
  set -e
  _assert_exit "host key: unknown reconciliation identity fails closed" \
    1 "$unknown_reconcile_rc"
  _assert_file_exists "host key: unknown reconciliation retains ownership" \
    "$lifecycle_snapshot_owner"
  _assert_file_exists "host key: unknown reconciliation retains trust state" \
    "$unknown_probe_snapshot"
  kill "$unknown_probe_pid" 2>/dev/null || true
  wait "$unknown_probe_pid" 2>/dev/null || true
  rm -rf "$unknown_probe_control"
  rm -f "$unknown_probe_snapshot" "$lifecycle_snapshot_owner"

  if [[ -n "$REAL_SSH_KEYGEN" ]]; then
    # Every failure class must stop before the detached process and state
    # boundary. These files use real OpenSSH keys; only network access remains
    # mocked by the surrounding test harness.
    preflight_cases_dir="$lifecycle_dir/preflight-cases"
    mkdir -p "$preflight_cases_dir"
    printf 'example.test %s\nother.test ssh-ed25519 NOTBASE64\n' \
      "$real_host_key" >"$preflight_cases_dir/malformed-unrelated"
    printf 'example.test %s\n' "$real_host_cert" >"$preflight_cases_dir/direct-cert"
    printf 'example.test %s\n' "$real_rsa_host_key" >"$preflight_cases_dir/unsupported-legacy-rsa"
    printf 'example.test %s\n' "$real_rsa_host_key" >"$preflight_cases_dir/unsupported-rsa-sha2"
    printf 'example.test %s\n' "$real_ecdsa_key" >"$preflight_cases_dir/unsupported-direct"
    printf '@cert-authority café.test %s\n' \
      "$real_ca_key" >"$preflight_cases_dir/non-ascii-authority"
    printf '@cert-authority example.test %s\n' \
      "$real_ca_key" >"$preflight_cases_dir/unsupported-ca"
    printf '@cert-authority example.test %s\nexample.test %s\n' \
      "$real_ca_key" "$real_host_key" >"$preflight_cases_dir/mixed-ca-direct"
    {
      printf '#'
      head -c 65535 /dev/zero | tr '\0' x
      printf '\nexample.test %s\n' "$real_host_key"
    } >"$preflight_cases_dir/overlong-comment"
    {
      printf 'example.test %s\n' "$real_host_key"
      printf '@revoked\0 other.test %s\n' "$real_old_host_key"
    } >"$preflight_cases_dir/nul-byte"

    preflight_hosts=('example.test:22' 'example.test:22' 'example.test:22' 'example.test:22'
      'example.test:22' 'café.test:22' 'example.test:22' 'example.test:22'
      'example.test:22' 'example.test:22')
    preflight_files=('malformed-unrelated' 'direct-cert' 'unsupported-legacy-rsa'
      'unsupported-rsa-sha2' 'unsupported-direct' 'non-ascii-authority' 'unsupported-ca'
      'mixed-ca-direct' 'overlong-comment' 'nul-byte')
    preflight_errors=('malformed known-hosts key' 'direct certificate pins are not supported'
      'only ssh-ed25519 can be verified before launch' 'only ssh-ed25519 can be verified before launch'
      'unsupported direct host key type' 'invalid upterm server address'
      'certificate-authority verification is not supported'
      'certificate-authority verification is not supported' 'known-hosts line is too long'
      'contains a NUL byte')
    # shellcheck disable=SC2329 # production invokes this network-boundary test double.
    ssh-keyscan() {
      printf 'ssh-keyscan %s\n' "$*" >>"$HOST_KEY_LOG"
      return 1
    }
    for ((preflight_index = 0; preflight_index < ${#preflight_files[@]}; preflight_index++)); do
      DS_UPTERM_HOST="${preflight_hosts[$preflight_index]}"
      DS_UPTERM_KNOWN_HOSTS="$preflight_cases_dir/${preflight_files[$preflight_index]}"
      rm -f "$lifecycle_pid" "$lifecycle_info" "$(_upterm_session_file)" \
        "$(_upterm_admin_file)" "$(_upterm_log_file)"
      _reset_tmux_log
      : >"$HOST_KEY_LOG"
      set +e
      output=$(_share_start "preflight-${preflight_files[$preflight_index]}" 2>&1)
      rc=$?
      set -e
      _assert_exit "host key: ${preflight_files[$preflight_index]} fails before launch" 1 "$rc"
      _assert_contains "host key: ${preflight_files[$preflight_index]} is actionable" \
        "${preflight_errors[$preflight_index]}" "$output"
      _assert_not_contains "host key: ${preflight_files[$preflight_index]} never invokes Upterm" \
        "upterm host" "$(_tmux_log)"
      _assert_not_contains "host key: ${preflight_files[$preflight_index]} starts no network probe" \
        "ssh-keyscan" "$(cat "$HOST_KEY_LOG")"
      _assert_file_missing "host key: ${preflight_files[$preflight_index]} creates no pid file" \
        "$lifecycle_pid"
      _assert_file_missing "host key: ${preflight_files[$preflight_index]} creates no session file" \
        "$(_upterm_session_file)"
      _assert_file_missing "host key: ${preflight_files[$preflight_index]} creates no admin file" \
        "$(_upterm_admin_file)"
      _assert_file_missing "host key: ${preflight_files[$preflight_index]} creates no log file" \
        "$(_upterm_log_file)"
      _assert_file_missing "host key: ${preflight_files[$preflight_index]} creates no share info" \
        "$lifecycle_info"
      _assert_file_missing "host key: ${preflight_files[$preflight_index]} removes its trust snapshot" \
        "$lifecycle_snapshot"
    done
    unset -f ssh-keyscan
    DS_UPTERM_HOST="example.test:22"
  fi

  if [[ -n "$REAL_SSH_KEYGEN" ]]; then
    selected_cert_known_hosts="$lifecycle_dir/selected-cert-known-hosts"
    printf 'example.test %s\n' "$real_host_key" >"$selected_cert_known_hosts"
    # shellcheck disable=SC2329 # production invokes this network-boundary test double.
    ssh-keyscan() {
      for scan_arg; do
        if [[ "$scan_arg" == -c ]]; then
          printf '%s\n' "$real_host_cert"
          return 0
        fi
      done
      printf 'example.test %s\n' "$real_host_key"
    }

    DS_UPTERM_KNOWN_HOSTS="$selected_cert_known_hosts"
    rm -f "$lifecycle_pid" "$lifecycle_info" "$(_upterm_session_file)" \
      "$(_upterm_admin_file)" "$(_upterm_log_file)"
    _reset_tmux_log
    set +e
    output=$(_share_start "selected-cert" 2>&1)
    rc=$?
    set -e
    _assert_exit "host key: selected certificate stops share start" 1 "$rc"
    _assert_contains "host key: selected certificate failure is actionable" \
      "host certificates are not supported" "$output"
    _assert_not_contains "host key: selected certificate never invokes Upterm" \
      "upterm host" "$(_tmux_log)"
    _assert_file_missing "host key: selected certificate creates no pid file" "$lifecycle_pid"
    _assert_file_missing "host key: selected certificate creates no session file" \
      "$(_upterm_session_file)"
    _assert_file_missing "host key: selected certificate creates no admin file" \
      "$(_upterm_admin_file)"
    _assert_file_missing "host key: selected certificate creates no log file" \
      "$(_upterm_log_file)"
    _assert_file_missing "host key: selected certificate creates no share info" \
      "$lifecycle_info"
    _assert_file_missing "host key: selected certificate removes its trust snapshot" \
      "$lifecycle_snapshot"
    unset -f ssh-keyscan
    rm -f "$lifecycle_pid" "$lifecycle_info" \
      "$(_upterm_session_file)" "$(_upterm_admin_file)" "$(_upterm_log_file)"
  fi

  if [[ -n "$REAL_SSH_KEYGEN" ]]; then
    # shellcheck source=/dev/null
    . "$_ds_test_dir/snapshots.sh"
  fi

  if [[ -n "$REAL_SSH_KEYGEN" ]]; then
    invalid_authorities=('foo[bar]:22' '[not:ipv6]:22')
    invalid_lookups=('foo[bar]' 'not:ipv6')
    for ((invalid_index = 0; invalid_index < ${#invalid_authorities[@]}; invalid_index++)); do
      invalid_known_hosts="$lifecycle_dir/invalid-$invalid_index-known-hosts"
      printf '@cert-authority %s %s\n' \
        "${invalid_lookups[$invalid_index]}" "$real_ca_key" >"$invalid_known_hosts"
      DS_UPTERM_HOST="${invalid_authorities[$invalid_index]}"
      DS_UPTERM_KNOWN_HOSTS="$invalid_known_hosts"
      rm -f "$lifecycle_pid" "$lifecycle_info" "$(_upterm_session_file)" \
        "$(_upterm_admin_file)" "$(_upterm_log_file)"
      _reset_tmux_log
      set +e
      output=$(_share_start "invalid-authority" 2>&1)
      rc=$?
      set -e
      _assert_exit "host key: invalid authority fails before CA delegation" 1 "$rc"
      _assert_contains "host key: invalid authority reports parser rejection" \
        "invalid upterm server address" "$output"
      _assert_not_contains "host key: invalid authority never invokes Upterm" \
        "upterm host" "$(_tmux_log)"
      _assert_file_missing "host key: invalid authority creates no pid file" "$lifecycle_pid"
      _assert_file_missing "host key: invalid authority creates no session file" \
        "$(_upterm_session_file)"
      _assert_file_missing "host key: invalid authority creates no admin file" \
        "$(_upterm_admin_file)"
      _assert_file_missing "host key: invalid authority creates no log file" \
        "$(_upterm_log_file)"
      _assert_file_missing "host key: invalid authority creates no share info" "$lifecycle_info"

      if [[ -f "$lifecycle_pid" ]]; then
        invalid_pid=$(cat "$lifecycle_pid" 2>/dev/null || true)
        if [[ "$invalid_pid" =~ ^[0-9]+$ ]]; then
          # shellcheck disable=SC2218 # A later audit double must not shadow cleanup.
          command kill "$invalid_pid" 2>/dev/null || true
        fi
      fi
      rm -f "$lifecycle_pid" "$lifecycle_info" "$(_upterm_session_file)" \
        "$(_upterm_admin_file)" "$(_upterm_log_file)"
    done
  fi
  DS_UPTERM_HOST=""
  DS_UPTERM_KNOWN_HOSTS=""
  DS_UPTERM_PID_FILE=""
fi

# ---------------------------------------------------------------------------
# Tests: Share TTL watcher
# ---------------------------------------------------------------------------

echo ""
echo "=== Share TTL watcher ==="

DS_UNSHARE_LOG="$MOCK_BIN/ds-unshare.log"
cat >"$MOCK_BIN/ds" <<MOCK
#!/usr/bin/env bash
printf 'expected=%s expiry=%s args=%s\n' \
  "\${DS_UPTERM_EXPECTED_TOKEN:-}" "\${DS_UPTERM_TTL_EXPIRY_TOKEN:-}" "\$*" \
  >>"${DS_UNSHARE_LOG}"
if [[ -n "\${MOCK_UPTERM_REAL_STOP_LOG:-}" ]]; then
  status=0
  env -u DS_SOURCED bash "$SCRIPT_DIR/../bin/ds" "\$@" \
    >>"\${MOCK_UPTERM_REAL_STOP_LOG}.out" 2>&1 || status=\$?
  printf '%s\n' "\$status" >>"\$MOCK_UPTERM_REAL_STOP_LOG"
  exit "\$status"
fi
MOCK
chmod +x "$MOCK_BIN/ds"

_reset_tmux_log
DS_UPTERM_PID_FILE="$(_upterm_pid_file)"
DS_UPTERM_SHARE_TTL=""
: >"$DS_UNSHARE_LOG"
ttl_token_a=11111111111111111111111111111111
ttl_token_b=22222222222222222222222222222222
ttl_control_a=$(_upterm_ttl_control_dir "$ttl_token_a")

ttl_old_umask=$(umask)
umask 000
_upterm_start_ttl_watcher 60 "ds" "$ttl_token_a"
umask "$ttl_old_umask"
_assert_file_exists "watcher: token-scoped watcher state is created" \
  "$ttl_control_a/watcher"
ttl_watcher_pid=""
# shellcheck disable=SC2034 # The reader requires an identity output variable.
ttl_watcher_identity=""
ttl_watcher_token=""
_upterm_read_pid_file "$ttl_control_a/watcher" \
  ttl_watcher_pid ttl_watcher_identity ttl_watcher_token
_assert_eq "watcher: process state carries the lifecycle token" \
  "$ttl_token_a" "$ttl_watcher_token"
ttl_dir_mode=$(stat -c '%a' "$ttl_control_a" 2>/dev/null || stat -f '%Lp' "$ttl_control_a")
ttl_file_mode=$(stat -c '%a' "$ttl_control_a/watcher" 2>/dev/null || stat -f '%Lp' "$ttl_control_a/watcher")
_assert_eq "watcher: control directory is private under umask 000" "700" "$ttl_dir_mode"
_assert_eq "watcher: state file is private under umask 000" "600" "$ttl_file_mode"

ttl_signal_audit="$(_tmpdir)/signals"
saved_ttl_kill=$(declare -f kill 2>/dev/null || true)
# shellcheck disable=SC2329 # Production cancellation would invoke this audit double.
kill() {
  [[ "${1:-}" == -0 ]] || printf '%s\n' "$*" >>"$ttl_signal_audit"
  command kill "$@"
}
_upterm_cancel_ttl_watcher "$ttl_token_a"
unset -f kill
[[ -z "$saved_ttl_kill" ]] || eval "$saved_ttl_kill"
_assert_file_missing "watcher: acknowledged cancellation removes exact state" \
  "$ttl_control_a"
if [[ ! -s "$ttl_signal_audit" ]]; then
  _pass "watcher: cancellation never signals a recovered PID or process group"
else
  _fail "watcher: cancellation signaled recovered state: $(<"$ttl_signal_audit")"
fi
for ((ttl_attempt = 0; ttl_attempt < 500; ttl_attempt++)); do
  command kill -0 "$ttl_watcher_pid" 2>/dev/null || break
  sleep 0.01
done
if command kill -0 "$ttl_watcher_pid" 2>/dev/null; then
  _fail "watcher: cooperative cancellation exits the watcher"
else
  _pass "watcher: cooperative cancellation exits the watcher"
fi

_upterm_cancel_ttl_watcher "$ttl_token_a"
_pass "watcher: cancellation is idempotent when exact state is absent"

_upterm_start_ttl_watcher 60 "ds" "$ttl_token_a"
ttl_first_pid=""
ttl_first_identity=""
ttl_first_token=""
_upterm_read_pid_file "$ttl_control_a/watcher" \
  ttl_first_pid ttl_first_identity ttl_first_token
_assert_eq "watcher: reset source state has the exact token" \
  "$ttl_token_a" "$ttl_first_token"
if _upterm_ttl_watcher_matches \
  "$ttl_first_pid" "$ttl_first_identity" "$ttl_token_a"; then
  _pass "watcher: reset source names the exact watcher"
else
  _fail "watcher: reset source does not name the exact watcher"
fi
_upterm_start_ttl_watcher 60 "ds" "$ttl_token_a"
ttl_second_pid=""
ttl_second_identity=""
ttl_second_token=""
_upterm_read_pid_file "$ttl_control_a/watcher" \
  ttl_second_pid ttl_second_identity ttl_second_token
_assert_eq "watcher: reset replacement state has the exact token" \
  "$ttl_token_a" "$ttl_second_token"
if _upterm_ttl_watcher_matches \
  "$ttl_second_pid" "$ttl_second_identity" "$ttl_token_a"; then
  _pass "watcher: reset replacement names the exact watcher"
else
  _fail "watcher: reset replacement does not name the exact watcher"
fi
if [[ "$ttl_first_pid" != "$ttl_second_pid" ]]; then
  _pass "watcher: reset replaces the exact token's watcher"
else
  _fail "watcher: reset did not replace the exact token's watcher"
fi
for ((ttl_attempt = 0; ttl_attempt < 500; ttl_attempt++)); do
  command kill -0 "$ttl_first_pid" 2>/dev/null || break
  sleep 0.01
done
if command kill -0 "$ttl_first_pid" 2>/dev/null; then
  _fail "watcher: reset waits for cooperative cancellation"
else
  _pass "watcher: reset waits for cooperative cancellation"
fi
_upterm_cancel_ttl_watcher "$ttl_token_a"

ttl_unrelated_dir=$(_upterm_ttl_control_dir "$ttl_token_a")
mkdir -m 700 "$ttl_unrelated_dir"
if [[ -x /usr/bin/setsid ]]; then
  /usr/bin/setsid sleep 300 &
else
  sleep 300 &
fi
ttl_unrelated_pid=$!
_track_test_pid "$ttl_unrelated_pid"
_upterm_write_pid_file \
  "$ttl_unrelated_dir/watcher" "$ttl_unrelated_pid" "$ttl_token_a"
_upterm_supervisor_write_status "$ttl_unrelated_dir/ready" "$ttl_token_a" ready
: >"$ttl_signal_audit"
# shellcheck disable=SC2329 # Production cancellation would invoke this audit double.
kill() {
  [[ "${1:-}" == -0 ]] || printf '%s\n' "$*" >>"$ttl_signal_audit"
  command kill "$@"
}
set +e
_upterm_cancel_ttl_watcher "$ttl_token_a" >/dev/null 2>&1
ttl_unrelated_rc=$?
set -e
unset -f kill
[[ -z "$saved_ttl_kill" ]] || eval "$saved_ttl_kill"
_assert_exit "watcher: unrelated command identity fails closed" 1 "$ttl_unrelated_rc"
if [[ ! -s "$ttl_signal_audit" ]] && command kill -0 "$ttl_unrelated_pid" 2>/dev/null; then
  _pass "watcher: stale PID or PGID state never signals an unrelated group"
else
  _fail "watcher: stale PID or PGID state affected an unrelated group"
fi
_assert_file_exists "watcher: unverifiable reused state is retained" \
  "$ttl_unrelated_dir/watcher"
command kill "$ttl_unrelated_pid" 2>/dev/null || true
wait "$ttl_unrelated_pid" 2>/dev/null || true
rm -rf "$ttl_unrelated_dir"

_upterm_start_ttl_watcher 60 "ds" "$ttl_token_a"
ttl_dead_pid=""
ttl_dead_identity=""
ttl_dead_token=""
_upterm_read_pid_file "$ttl_control_a/watcher" \
  ttl_dead_pid ttl_dead_identity ttl_dead_token
_assert_eq "watcher: death fixture state has the exact token" \
  "$ttl_token_a" "$ttl_dead_token"
command kill -KILL "$ttl_dead_pid" 2>/dev/null || true
wait "$ttl_dead_pid" 2>/dev/null || true
if _upterm_pid_matches_identity "$ttl_dead_pid" "$ttl_dead_identity"; then
  _fail "watcher: killed death fixture still has its recorded identity"
else
  _pass "watcher: killed death fixture no longer has its recorded identity"
fi
for ((ttl_attempt = 0; ttl_attempt < 500; ttl_attempt++)); do
  command kill -0 "$ttl_dead_pid" 2>/dev/null || break
  sleep 0.01
done
set +e
_upterm_cancel_ttl_watcher "$ttl_token_a" >/dev/null 2>&1
ttl_dead_rc=$?
set -e
_assert_exit "watcher: dead watcher without acknowledgement fails closed" 1 "$ttl_dead_rc"
_assert_file_exists "watcher: dead watcher state is retained" "$ttl_control_a/watcher"
rm -rf "$ttl_control_a"

mkdir -m 700 "$ttl_control_a"
printf 'malformed\n' >"$ttl_control_a/watcher"
set +e
_upterm_cancel_ttl_watcher "$ttl_token_a" >/dev/null 2>&1
ttl_malformed_rc=$?
set -e
_assert_exit "watcher: malformed state fails closed" 1 "$ttl_malformed_rc"
_assert_file_exists "watcher: malformed state is retained" "$ttl_control_a/watcher"
rm -rf "$ttl_control_a"

_upterm_start_ttl_watcher 60 "ds" "$ttl_token_a"
saved_ttl_write_state=$(declare -f _upterm_write_token_state)
_upterm_write_token_state() {
  [[ "$2" != request ]]
}
set +e
_upterm_cancel_ttl_watcher "$ttl_token_a" >/dev/null 2>&1
ttl_cancel_failure_rc=$?
set -e
eval "$saved_ttl_write_state"
_assert_exit "watcher: cancellation publication failure is reported" \
  1 "$ttl_cancel_failure_rc"
_assert_file_exists "watcher: cancellation failure retains exact state" \
  "$ttl_control_a/watcher"
_upterm_cancel_ttl_watcher "$ttl_token_a"

ttl_symlink_victim=$(_tmpdir)
printf 'victim\n' >"$ttl_symlink_victim/keep"
ln -s "$ttl_symlink_victim" "$ttl_control_a"
set +e
_upterm_start_ttl_watcher 60 "ds" "$ttl_token_a" >/dev/null 2>&1
ttl_symlink_rc=$?
set -e
_assert_exit "watcher: planted control symlink is rejected" 1 "$ttl_symlink_rc"
_assert_file_content "watcher: planted symlink target is untouched" \
  "victim" "$ttl_symlink_victim/keep"
rm -f "$ttl_control_a"

: >"$DS_UNSHARE_LOG"
_upterm_start_ttl_watcher 1 "myses" "$ttl_token_a"
for ((ttl_attempt = 0; ttl_attempt < 1000; ttl_attempt++)); do
  [[ -s "$DS_UNSHARE_LOG" ]] && break
  sleep 0.01
done
unshare_calls=$(<"$DS_UNSHARE_LOG")
_assert_contains "watcher: expiry carries its expected lifecycle token" \
  "expected=$ttl_token_a expiry=$ttl_token_a args=--unshare myses --share-via upterm" "$unshare_calls"
for ((ttl_attempt = 0; ttl_attempt < 500; ttl_attempt++)); do
  [[ ! -e "$ttl_control_a" && ! -L "$ttl_control_a" ]] && break
  sleep 0.01
done
_assert_file_missing "watcher: natural expiry removes exact watcher state" \
  "$ttl_control_a"

_test_ttl_busy_expiry() {
  local fixture
  fixture=$(_tmpdir) || return 1
  DS_STATE_DIR="$fixture/state" _test_ttl_busy_expiry_in_fixture "$1" "$fixture"
}

_test_ttl_busy_expiry_in_fixture() (
  local outcome="$1" fixture="$2" operation_token="" token control attempt second
  export MOCK_UPTERM_REAL_STOP_LOG="$fixture/expiry"
  DS_SHARE_INFO_FILE="$(_default_share_info_file)"
  DS_UPTERM_PID_FILE=""
  DS_UPTERM_HOST=""
  DS_UPTERM_KNOWN_HOSTS=""
  DS_UPTERM_GITHUB_USER="testuser"
  DS_UPTERM_PUSH=""
  trap '
    [[ -z "${operation_token:-}" ]] || _upterm_release_operation_lock "$operation_token"
    _share_stop ttl-busy >/dev/null 2>&1 || true
  ' EXIT
  DS_UPTERM_SHARE_TTL=1 MOCK_UPTERM_SLEEP=30 _share_start ttl-busy >/dev/null || return 1
  _upterm_read_snapshot_owner "$(_upterm_known_hosts_owner_file)" || return 1
  token="$_UPTERM_SNAPSHOT_TOKEN"
  control=$(_upterm_ttl_control_dir "$token") || return 1
  _upterm_acquire_operation_lock operation_token || return 1

  # Require two completed expiry attempts before permitting the lock to be
  # released. A one-shot watcher disappears after the first busy exit.
  for ((attempt = 0; attempt < 1000; attempt++)); do
    [[ -d "$control" ]] || break
    if [[ -r "$MOCK_UPTERM_REAL_STOP_LOG" ]] && {
      read -r _ && read -r second
    } <"$MOCK_UPTERM_REAL_STOP_LOG"; then
      break
    fi
    sleep 0.01
  done
  if [[ -z "${second:-}" || ! -d "$control" || ! -f "$DS_SHARE_INFO_FILE" ]]; then
    echo "expiry did not retry a busy lifecycle operation" >&2
    [[ ! -f "$MOCK_UPTERM_REAL_STOP_LOG.out" ]] || cat "$MOCK_UPTERM_REAL_STOP_LOG.out" >&2
    return 1
  fi

  if [[ "$outcome" == cancel ]]; then
    # A reset or explicit stop holds this lock while waiting for cancellation.
    _upterm_cancel_ttl_watcher "$token" || return 1
    [[ ! -e "$control" && -f "$DS_SHARE_INFO_FILE" ]] || return 1
  else
    _upterm_release_operation_lock "$operation_token" || return 1
    operation_token=""
    for ((attempt = 0; attempt < 1000; attempt++)); do
      [[ -e "$control" || -e "$DS_SHARE_INFO_FILE" ]] || return 0
      sleep 0.01
    done
    cat "$MOCK_UPTERM_REAL_STOP_LOG.out" >&2
    return 1
  fi
)
if _test_ttl_busy_expiry expire; then
  _pass "watcher: expiry stops the share after a busy lifecycle operation"
else
  _fail "watcher: expiry stops the share after a busy lifecycle operation"
fi
if _test_ttl_busy_expiry cancel; then
  _pass "watcher: busy expiry acknowledges exact cancellation under the lifecycle lock"
else
  _fail "watcher: busy expiry acknowledges exact cancellation under the lifecycle lock"
fi

ttl_guard_dir=$(_tmpdir)
ttl_guard_snapshot=$(_upterm_known_hosts_snapshot_file "$ttl_token_b")
printf 'guard\n' >"$ttl_guard_snapshot"
ttl_guard_pid=""
_upterm_current_pid ttl_guard_pid
_upterm_write_snapshot_owner create starting "$ttl_guard_pid" \
  "$ttl_token_b" "$ttl_guard_snapshot"
set +e
DS_UPTERM_EXPECTED_TOKEN="$ttl_token_a" \
  _upterm_share_stop_locked "newer" >"$ttl_guard_dir/output" 2>&1
ttl_guard_rc=$?
set -e
_assert_exit "watcher: old-token expiry cannot stop a newer lifecycle" 1 "$ttl_guard_rc"
_upterm_read_snapshot_owner "$(_upterm_known_hosts_owner_file)"
_assert_eq "watcher: newer lifecycle token remains owned" \
  "$ttl_token_b" "$_UPTERM_SNAPSHOT_TOKEN"
rm -f "$(_upterm_known_hosts_owner_file)" "$ttl_guard_snapshot"

# --- TTL=0 disables the watcher ---
DS_UPTERM_SHARE_TTL="0"
export MOCK_SESSIONS="ds"
DS_UPTERM_GITHUB_USER="testuser"
DS_SHARE_INFO_FILE="$(_default_share_info_file)"
DS_UPTERM_PID_FILE="$(_upterm_pid_file)"
SESSION="ds" HOST=""
result=$(_do_share 2>&1) || true
_assert_not_contains "ttl=0: no auto-expire message" "auto-expire" "$result"
# Clean up share state through the token-owning lifecycle path.
_share_stop "ds" >/dev/null 2>&1 || true

# --- TTL>0 creates watcher on successful share ---
# Note: _do_share must NOT be captured in $() because the mock upterm starts
# background jobs (the hosted_cmd loop) that would make the subshell hang.
# Use a temp file to capture output instead.
_share_out=$(_tmpdir)/share.out
DS_UPTERM_SHARE_TTL="3600"
DS_UPTERM_PRIVATE_KEY="$TEST_HOME/.ssh/test_upterm_key"
DS_UPTERM_KNOWN_HOSTS=""
DS_UPTERM_HOST=""
DS_UPTERM_AUTHORIZED_KEYS=""
DS_UPTERM_PUSH=""
export MOCK_SESSIONS="ds"
DS_UPTERM_GITHUB_USER="testuser"
DS_SHARE_INFO_FILE="$(_default_share_info_file)"
DS_UPTERM_PID_FILE="$(_upterm_pid_file)"
SESSION="ds" HOST=""
_do_share >"$_share_out" 2>&1 || true
result=$(cat "$_share_out")
_assert_contains "ttl>0: auto-expire message shown" "auto-expire" "$result"
_upterm_read_snapshot_owner "$(_upterm_known_hosts_owner_file)"
share_watcher_token="$_UPTERM_SNAPSHOT_TOKEN"
share_watcher_control=$(_upterm_ttl_control_dir "$share_watcher_token")
_assert_file_exists "ttl>0: token-scoped watcher created on share" \
  "$share_watcher_control/watcher"
share_watcher_pid=""
share_watcher_identity=""
share_watcher_state_token=""
_upterm_read_pid_file "$share_watcher_control/watcher" \
  share_watcher_pid share_watcher_identity share_watcher_state_token
_assert_eq "ttl>0: watcher state matches the active lifecycle token" \
  "$share_watcher_token" "$share_watcher_state_token"
if _upterm_ttl_watcher_matches \
  "$share_watcher_pid" "$share_watcher_identity" "$share_watcher_token"; then
  _pass "ttl>0: watcher state names the exact live watcher"
else
  _fail "ttl>0: watcher state does not name the exact live watcher"
fi

# --- _share_stop cancels the watcher ---
SESSION="ds" HOST=""
_do_unshare 2>&1 || true
_assert_file_missing "unshare: exact TTL watcher state removed" "$share_watcher_control"
if [[ "$share_watcher_pid" =~ ^[0-9]+$ ]] && kill -0 "$share_watcher_pid" 2>/dev/null; then
  _fail "unshare: watcher process killed"
else
  _pass "unshare: watcher process killed"
fi

# --- Access: who may join a share ---
# The stand-in accepts any arguments, so a lost restriction shows only here.
_share_access_out=$(_tmpdir)/share.out
# Share once and leave the arguments of `upterm host` in _share_access_args.
# In a subshell, because a missing session exits the whole command. A question
# that should not come up fails instead of waiting at the developer's terminal.
_share_access_start() {
  _reset_tmux_log
  _share_access_rc=0
  (
    # shellcheck disable=SC2162,SC2329 # _share_start asks through read -r.
    read() { [[ "$*" != *'[y/N]'* ]] && builtin read "$@"; }
    MOCK_UPTERM_SLEEP=60 _do_share
  ) >"$_share_access_out" 2>&1 </dev/null || _share_access_rc=$?
  _share_access_args=$(grep '^upterm host ' "$TMUX_LOG" || true)
}
export MOCK_SESSIONS="ds"
SESSION="ds"
_share_access_ttl=$(_tmpdir)/ttl
_share_access_watcher=$(declare -f _upterm_start_ttl_watcher)
# shellcheck disable=SC2329 # A successful share starts the watcher.
_upterm_start_ttl_watcher() { printf '%s\n' "$1" >"$_share_access_ttl"; }
DS_UPTERM_SHARE_TTL="" DS_UPTERM_GITHUB_USER="testuser" DS_UPTERM_AUTHORIZED_KEYS="" \
  _share_access_start
eval "$_share_access_watcher"
_assert_file_content "share access: a share expires after an hour by default" \
  3600 "$_share_access_ttl"
_assert_exit "share access: sharing with a GitHub user succeeds" 0 "$_share_access_rc"
_assert_contains "share access: only the GitHub user may join" \
  " --github-user testuser " "$_share_access_args"
_assert_not_contains "share access: no key file without the setting" \
  "--authorized-keys" "$_share_access_args"

# Killing a shared session must end its share. The real command runs, because it
# has to load the plugin for that by itself.
_share_access_kill() {
  local option="$1"
  shift
  _reset_tmux_log
  _share_access_rc=0
  env -u DS_SOURCED -u DS_SHARE_VIA -u TMUX MOCK_DS_MANAGED=ds \
    "$BASH" "$SCRIPT_DIR/../bin/ds" "$option" "$@" >"$_share_access_out" 2>&1 </dev/null ||
    _share_access_rc=$?
  _assert_exit "share access: ds $option on a shared session succeeds" 0 "$_share_access_rc"
  _assert_contains "share access: ds $option kills the session" "kill-session" "$(_tmux_log)"
  _assert_contains "share access: ds $option ends the share" \
    "stopped sharing" "$(<"$_share_access_out")"
  _assert_file_missing "share access: ds $option leaves no share" \
    "$(_upterm_known_hosts_owner_file)"
}
_share_access_kill -k :ds

DS_UPTERM_SHARE_TTL=0 DS_UPTERM_GITHUB_USER="" DS_UPTERM_AUTHORIZED_KEYS="$TEST_HOME/team keys" \
  _share_access_start
_assert_exit "share access: sharing with a key file succeeds" 0 "$_share_access_rc"
_assert_contains "share access: only the key file's owners may join" \
  " --authorized-keys $TEST_HOME/team keys " "$_share_access_args"
_assert_not_contains "share access: no GitHub user without the setting" \
  "--github-user" "$_share_access_args"
_share_access_kill --killall
# Leave nothing running for the later suites when a check above failed.
_share_stop ds >/dev/null 2>&1 || true

# Without a restriction only an explicit yes at a terminal may start a share.
# The real command runs, as the question reads the controlling terminal.
_share_access_warning="Anyone with"
_share_access_settings=()
_share_access_ask() {
  local desc="$1" expected_rc="$2" expected_share="$3"
  shift 3
  _reset_tmux_log
  _share_access_rc=0
  env -u DS_SOURCED -u DS_UPTERM_GITHUB_USER -u DS_UPTERM_AUTHORIZED_KEYS -u TMUX \
    DS_SHARE_VIA=upterm DS_STATE_DIR="$_share_access_state" DS_UPTERM_SHARE_TTL=0 \
    DS_UPTERM_KNOWN_HOSTS="" DS_UPTERM_HOST="" DS_UPTERM_PUSH="" DS_UPTERM_PID_FILE="" \
    DS_SHARE_INFO_FILE="" "${_share_access_settings[@]+"${_share_access_settings[@]}"}" \
    "$REAL_PYTHON3" -I "$@" >"$_share_access_out" 2>&1 </dev/null ||
    _share_access_rc=$?
  _assert_exit "share access: $desc: exit status" "$expected_rc" "$_share_access_rc"
  _assert_contains "share access: $desc: warns" \
    "$_share_access_warning" "$(<"$_share_access_out")"
  _assert_eq "share access: $desc: shares started" \
    "$expected_share" "$(grep -c '^upterm host ' "$TMUX_LOG" || true)"
}
if [[ -n "$REAL_PYTHON3" ]]; then
  _share_access_state=$(_tmpdir)
  _share_access_ds=("$BASH" "$SCRIPT_DIR/../bin/ds" --share :ds)
  _share_access_pty=("$SCRIPT_DIR/pty-login.py" --timeout 30)
  _share_access_ask "no terminal" 1 0 -c \
    'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' "${_share_access_ds[@]}"
  answer=y _share_access_ask "no terminal, answer=y in the environment" 1 0 -c \
    'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' "${_share_access_ds[@]}"
  _share_access_ask "just Enter" 1 0 "${_share_access_pty[@]}" $'\n' -- "${_share_access_ds[@]}"
  _assert_contains "share access: just Enter: says how to restrict the share" \
    "set github-user or authorized-keys" "$(<"$_share_access_out")"
  _share_access_ask "no" 1 0 "${_share_access_pty[@]}" $'n\n' -- "${_share_access_ds[@]}"
  _share_access_ask "another letter" 1 0 "${_share_access_pty[@]}" $'x\n' -- "${_share_access_ds[@]}"
  _share_access_ask "yes" 0 1 "${_share_access_pty[@]}" $'y\n' -- "${_share_access_ds[@]}"
  # Its share outlives the command, and `ds` asks nothing while one runs.
  DS_STATE_DIR="$_share_access_state" DS_UPTERM_PID_FILE="" _share_stop ds >/dev/null 2>&1 || true
  # The other question: a server of one's own without a known key.
  _share_access_warning="without host key"
  _share_access_settings=(DS_UPTERM_HOST=relay.example:22 DS_UPTERM_GITHUB_USER=testuser)
  answer=y _share_access_ask "unknown server, answer=y in the environment" 1 0 -c \
    'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' "${_share_access_ds[@]}"
  DS_STATE_DIR="$_share_access_state" DS_UPTERM_PID_FILE="" _share_stop ds >/dev/null 2>&1 || true
else
  echo "  SKIP: python3 not installed (share access question)"
fi

# Reset sharing vars for remaining tmux tests
# shellcheck disable=SC2034  # sourced helpers read these globals dynamically.
DS_SHARE_VIA=""
# shellcheck disable=SC2034  # sourced helpers read these globals dynamically.
DS_NO_ATTACH=0
# shellcheck disable=SC2034  # sourced helpers read this global dynamically.
DS_SHARE_INFO_FILE=""
DS_UPTERM_PID_FILE=""
DS_UPTERM_GITHUB_USER=""
DS_UPTERM_AUTHORIZED_KEYS=""
DS_UPTERM_PUSH=""
DS_UPTERM_SHARE_TTL=""
# shellcheck disable=SC2034 # Sourced ds functions read this global.
SESSION=""
# shellcheck disable=SC2034  # sourced helpers read this global dynamically.
HOST=""
