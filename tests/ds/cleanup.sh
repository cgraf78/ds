# shellcheck shell=bash
# shellcheck disable=SC2317
: "${_ds_test_dir:?Run bash tests/ds-test}"

set +e
(
  CLEANUP_PIDS=()
  CLEANUP_PID_IDENTITIES=()
  reuse_identity="Mon Jan 1 00:00:00 2026"
  # shellcheck disable=SC2329 # The cleanup tracker invokes this test double.
  _test_pid_identity() {
    # shellcheck disable=SC2034 # Branches assign the caller's dynamic local.
    case "$2" in
      _ttp_identity) _ttp_identity="$reuse_identity" ;;
      current) current="$reuse_identity" ;;
      *) return 1 ;;
    esac
  }
  _track_test_pid 4242 || exit 1
  reuse_identity="Tue Jan 2 00:00:00 2026"
  _track_test_pid 4242 || exit 1
  [[ "${#CLEANUP_PIDS[@]}" -eq 1 &&
    "${CLEANUP_PID_IDENTITIES[0]}" == "$reuse_identity" ]] || exit 1
  reuse_identity="Wed Jan 3 00:00:00 2026"
  printf '%s\n' "$reuse_identity" >"$TEST_PID_LEDGER/4242"
  chmod 600 "$TEST_PID_LEDGER/4242"
  _ingest_test_pid_ledger
  [[ "${CLEANUP_PID_IDENTITIES[0]}" == "$reuse_identity" ]] || exit 1
  printf 'Mon Jan 1 00:00:00 2026\n' >"$TEST_PID_LEDGER/4242"
  reuse_identity="Thu Jan 4 00:00:00 2026"
  _track_test_pid 4242 || exit 1
  _ingest_test_pid_ledger
  reuse_status=1
  [[ "${#CLEANUP_PIDS[@]}" -eq 1 &&
    "${CLEANUP_PID_IDENTITIES[0]}" == "$reuse_identity" ]] && reuse_status=0
  rm -f "$TEST_PID_LEDGER/4242"
  exit "$reuse_status"
)
cleanup_reuse_rc=$?
set -e
_assert_exit "test cleanup: PID reuse replaces stale tracked lifetimes" \
  0 "$cleanup_reuse_rc"

cleanup_snapshot_output=$(bash -c '
  source "$1"
  CLEANUP_PIDS=(101)
  CLEANUP_PID_IDENTITIES=("Mon Jan 1 00:00:00 2026")
  # The table deliberately lists a grandchild before its parent and has
  # multiple children on both branches, plus a process outside the tree.
  ps() {
    [[ "$*" == "-axo pid=,ppid=,lstart=" ]] || return 1
    local row
    for row in "104 102" "101 1" "102 101" "103 101" "107 101" "105 103" "106 102" "201 200"; do
      printf "%s Mon Jan 1 00:00:00 2026\n" "$row"
    done
  }
  _snapshot_test_forest 101 || exit "$?"
  printf "%s\n" "${TEST_TREE_PIDS[*]}"
  CLEANUP_PIDS=()
  CLEANUP_PID_IDENTITIES=()
' bash "$SCRIPT_DIR/test-helpers.sh")
_assert_eq "test cleanup: snapshot includes sibling branches and their children" \
  '101 102 103 107 104 106 105' "$cleanup_snapshot_output"

cleanup_snapshot_failure_dir=$(_tmpdir)
cleanup_snapshot_failure_log=$cleanup_snapshot_failure_dir/signals
cleanup_snapshot_failure_output=$(bash -c '
  source "$1"
  signal_log=$2
  CLEANUP_PIDS=(101 102)
  CLEANUP_PID_IDENTITIES=("Mon Jan 1 00:00:00 2026" "stale identity")
  ps() {
    case "$1:$2" in
      -axo:pid=,ppid=,lstart=) printf "%s\n" "103 101 Mon Jan 1 00:00:00 2026"; return 29 ;;
      -o:lstart=) printf "%s\n" "Mon Jan 1 00:00:00 2026" ;;
      -o:stat=)
        if grep -Fqx -- "-TERM $4" "$signal_log" 2>/dev/null; then
          printf "Z\n"
        else
          printf "S\n"
        fi
        ;;
      *) return 1 ;;
    esac
  }
  kill() { printf "%s\n" "$*" >>"$signal_log"; }
  result=0
  _cleanup_test_pids || result=$?
  printf "cleanup status: %s\n" "$result"
' bash "$SCRIPT_DIR/test-helpers.sh" "$cleanup_snapshot_failure_log" 2>&1)
_assert_contains "test cleanup: incomplete snapshot fails cleanup" \
  'cleanup status: 1' "$cleanup_snapshot_failure_output"
_assert_file_content "test cleanup: snapshot failure signals only the still-owned root" \
  '-TERM 101' "$cleanup_snapshot_failure_log"

cleanup_reused_root_dir=$(_tmpdir)
cleanup_reused_root_log=$cleanup_reused_root_dir/signals
# shellcheck disable=SC2016 # The child Bash expands its own fixture variables.
cleanup_reused_root_output=$("$BASH" -u -c '
  source "$1"
  signal_log=$2
  CLEANUP_PIDS=(101 102)
  CLEANUP_PID_IDENTITIES=("Mon Jan 1 00:00:00 2026" "old identity")
  ps() {
    case "$1:$2" in
      -axo:*)
        printf "%s\n" "101 1 Mon Jan 1 00:00:00 2026" "102 1 Tue Jan 2 00:00:00 2026" \
          "103 101 Wed Jan 3 00:00:00 2026" "104 102 Thu Jan 4 00:00:00 2026"
        ;;
      -o:lstart=)
        case "$4" in
          101) printf "%s\n" "Mon Jan 1 00:00:00 2026" ;;
          102) printf "%s\n" "Tue Jan 2 00:00:00 2026" ;;
          103) printf "%s\n" "Wed Jan 3 00:00:00 2026" ;;
          104) printf "%s\n" "Thu Jan 4 00:00:00 2026" ;;
        esac
        ;;
      -o:stat=)
        if grep -Fqx -- "-TERM $4" "$signal_log" 2>/dev/null; then
          printf "Z\n"
        else
          printf "S\n"
        fi
        ;;
      *) return 1 ;;
    esac
  }
  kill() { printf "%s\n" "$*" >>"$signal_log"; }
  _terminate_test_tree 102 KILL || exit "$?"
  _cleanup_test_pids
' bash "$SCRIPT_DIR/test-helpers.sh" "$cleanup_reused_root_log" 2>&1)
_assert_eq "test cleanup: reused-root cleanup completes" '' "$cleanup_reused_root_output"
_assert_file_content "test cleanup: a reused PID and its descendants are not signaled" \
  $'-TERM 101\n-TERM 103' "$cleanup_reused_root_log"

# Prove invocation cleanup can terminate a tracked nested background tree
# without signaling the process group shared with the test runner.
cleanup_tree_dir=$(_tmpdir)
cleanup_tree_child_file="$cleanup_tree_dir/child"
bash -c 'sleep 300 & printf "%s\n" "$!" >"$1"; wait' \
  bash "$cleanup_tree_child_file" &
cleanup_tree_root=$!
_track_test_pid "$cleanup_tree_root"
for ((cleanup_tree_attempt = 0; cleanup_tree_attempt < 500; cleanup_tree_attempt++)); do
  [[ -s "$cleanup_tree_child_file" ]] && break
  sleep 0.01
done
cleanup_tree_child=$(<"$cleanup_tree_child_file")
cleanup_tree_child_identity=""
_test_pid_identity "$cleanup_tree_child" cleanup_tree_child_identity
_terminate_test_tree "$cleanup_tree_root" TERM
wait "$cleanup_tree_root" 2>/dev/null || true
if _wait_for_test_pid_exit "$cleanup_tree_child" "$cleanup_tree_child_identity"; then
  _pass "test cleanup: tracked nested child is terminated"
else
  _fail "test cleanup: tracked nested child is terminated"
fi

cleanup_order_dir=$(_tmpdir)
cleanup_order_child_file="$cleanup_order_dir/child"
cleanup_order_parent_file="$cleanup_order_dir/parent"
cleanup_order_log="$cleanup_order_dir/signals"
bash -c '
  set -euo pipefail
  . "$1"
  bash -c '\''
    trap "exit 0" TERM
    sleep 300 &
    printf "%s\n" "$!" >"$1"
    while :; do sleep 1; done
  '\'' bash "$2" &
  parent=$!
  printf "%s\n" "$parent" >"$3"
  for ((attempt = 0; attempt < 500; attempt++)); do
    [[ -s "$2" ]] && break
    sleep 0.01
  done
  child=$(<"$2")
  signal_log=$4
  _track_test_pid "$child"
  _track_test_pid "$parent"
  kill() {
    printf "%s %s\n" "$1" "$2" >>"$signal_log"
    builtin kill "$@"
  }
  _cleanup_test_pids
' bash "$SCRIPT_DIR/test-helpers.sh" "$cleanup_order_child_file" \
  "$cleanup_order_parent_file" "$cleanup_order_log"
cleanup_order_first_term=$(awk '$1 == "-TERM" { print $2; exit }' "$cleanup_order_log")
_assert_file_content "test cleanup: child-first registration still signals parent first" \
  "$cleanup_order_first_term" "$cleanup_order_parent_file"

cleanup_identity_dir=$(_tmpdir)
cleanup_identity_trigger_file="$cleanup_identity_dir/trigger"
cleanup_identity_victim_file="$cleanup_identity_dir/victim"
cleanup_identity_log="$cleanup_identity_dir/signals"
bash -c '
  set -euo pipefail
  . "$1"
  bash -c '\''sleep 300 </dev/null >/dev/null 2>&1 & printf "%s\n" "$!" >"$1"'\'' \
    bash "$2"
  bash -c '\''sleep 300 </dev/null >/dev/null 2>&1 & printf "%s\n" "$!" >"$1"'\'' \
    bash "$3"
  trigger=$(<"$2")
  victim=$(<"$3")
  cleanup_identity_probe() {
    local rc=$?
    builtin kill -KILL "${trigger:-}" "${victim:-}" 2>/dev/null || true
    _cleanup || true
    return "$rc"
  }
  trap cleanup_identity_probe EXIT
  signal_log=$4
  marker="$signal_log.identity-changed"
  _track_test_pid "$trigger"
  _track_test_pid "$victim"
  _test_pid_still_live() {
    local pid="$1" expected="$2" status
    [[ "$pid" == "$victim" && -e "$marker" ]] && return 1
    _test_pid_still_owned "$pid" "$expected" || return 1
    status=$(LC_ALL=C command ps -o stat= -p "$pid" 2>/dev/null) || return 1
    [[ "$status" != *Z* ]]
  }
  kill() {
    printf "%s %s\n" "$1" "$2" >>"$signal_log"
    [[ "$2" != "$trigger" || "$1" != -TERM ]] || : >"$marker"
    builtin kill "$@"
  }
  _cleanup_test_pids
  builtin kill -KILL "$victim" 2>/dev/null || true
  trigger=""
  victim=""
' bash "$SCRIPT_DIR/test-helpers.sh" "$cleanup_identity_trigger_file" \
  "$cleanup_identity_victim_file" "$cleanup_identity_log"
cleanup_identity_victim=$(<"$cleanup_identity_victim_file")
if awk -v victim="$cleanup_identity_victim" '$2 == victim { found = 1 } END { exit !found }' \
  "$cleanup_identity_log"; then
  _fail "test cleanup: signal boundaries revalidate exact PID identity"
else
  _pass "test cleanup: signal boundaries revalidate exact PID identity"
fi

cleanup_exit_dir=$(_tmpdir)
cleanup_exit_child_file="$cleanup_exit_dir/child"
cleanup_exit_identity_file="$cleanup_exit_dir/identity"
bash -c '
  set -euo pipefail
  . "$1"
  bash -c '\''sleep 300 & printf "%s\n" "$!" >"$1"; wait'\'' \
    bash "$2" &
  root=$!
  _track_test_pid "$root"
  for ((attempt = 0; attempt < 500; attempt++)); do
    [[ -s "$2" ]] && break
    sleep 0.01
  done
  child=$(<"$2")
  identity=""
  _test_pid_identity "$child" identity
  printf "%s\n" "$identity" >"$3"
' bash "$SCRIPT_DIR/test-helpers.sh" "$cleanup_exit_child_file" \
  "$cleanup_exit_identity_file" &
cleanup_exit_probe=$!
_track_test_pid "$cleanup_exit_probe"
cleanup_exit_deadline=$((SECONDS + 20))
while ((SECONDS < cleanup_exit_deadline)); do
  kill -0 "$cleanup_exit_probe" 2>/dev/null || break
  sleep 0.01
done
if kill -0 "$cleanup_exit_probe" 2>/dev/null; then
  _fail "test cleanup: EXIT cleanup completes under a bounded condition"
  _terminate_test_tree "$cleanup_exit_probe" KILL
else
  _pass "test cleanup: EXIT cleanup completes under a bounded condition"
fi
wait "$cleanup_exit_probe" 2>/dev/null || true
cleanup_exit_child=$(<"$cleanup_exit_child_file")
cleanup_exit_identity=$(<"$cleanup_exit_identity_file")
if _wait_for_test_pid_exit "$cleanup_exit_child" "$cleanup_exit_identity"; then
  _pass "test cleanup: EXIT cleanup removes its tracked descendant"
else
  _fail "test cleanup: EXIT cleanup removes its tracked descendant"
fi

ledger_exit_dir=$(_tmpdir)
ledger_exit_child_file="$ledger_exit_dir/child"
ledger_exit_mode_file="$ledger_exit_dir/mode"
bash -c '
  set -euo pipefail
  umask 000
  . "$1"
  sleep 86400 &
  child=$!
  read -r weekday month day clock year extra \
    < <(LC_ALL=C ps -o lstart= -p "$child")
  printf "%s %s %s %s %s\n" \
    "$weekday" "$month" "$day" "$clock" "$year" \
    >"$DS_TEST_PID_LEDGER/$child"
  chmod 600 "$DS_TEST_PID_LEDGER/$child"
  if stat -c "%a" "$DS_TEST_PID_LEDGER/$child" >"$3" 2>/dev/null; then :; else
    stat -f "%Lp" "$DS_TEST_PID_LEDGER/$child" >"$3"
  fi
  printf "%s\n" "$child" >"$2"
' bash "$SCRIPT_DIR/test-helpers.sh" "$ledger_exit_child_file" \
  "$ledger_exit_mode_file"
ledger_exit_child=$(<"$ledger_exit_child_file")
_assert_file_content "test cleanup: ledger entry is private under umask 000" \
  "600" "$ledger_exit_mode_file"
if kill -0 "$ledger_exit_child" 2>/dev/null; then
  _fail "test cleanup: EXIT reaps an exact ledger-owned adopted child"
else
  _pass "test cleanup: EXIT reaps an exact ledger-owned adopted child"
fi

ps_security_root=$(_tmpdir)
ps_security_victim="$ps_security_root/victim"
ps_security_link="$ps_security_root/planted"
ps_security_result="$ps_security_root/result"
printf 'unchanged\n' >"$ps_security_victim"
ln -s "$ps_security_victim" "$ps_security_link"
bash -c '
  set -euo pipefail
  . "$1"
  umask 000
  TEST_PS_DIR="$2"
  TEST_PS_FILE="$TEST_PS_DIR/processes"
  _test_ps_output_file
  if stat -c "%a" "$TEST_PS_DIR" >"$3.dir" 2>/dev/null; then :; else
    stat -f "%Lp" "$TEST_PS_DIR" >"$3.dir"
  fi
  if stat -c "%a" "$TEST_PS_FILE" >"$3.file" 2>/dev/null; then :; else
    stat -f "%Lp" "$TEST_PS_FILE" >"$3.file"
  fi
  IFS= read -r dir_mode <"$3.dir"
  IFS= read -r file_mode <"$3.file"
  replaced=no
  [[ "$TEST_PS_DIR" == "$2" ]] || replaced=yes
  printf "dir=%s\nfile=%s\nreplaced=%s\n" \
    "$dir_mode" "$file_mode" "$replaced" \
    >"$3"
' bash "$SCRIPT_DIR/test-helpers.sh" "$ps_security_link" "$ps_security_result"
_assert_contains "test cleanup: process snapshot rejects planted symlink state" \
  "replaced=yes" "$(<"$ps_security_result")"
_assert_contains "test cleanup: process snapshot directory is private under umask 000" \
  "dir=700" "$(<"$ps_security_result")"
_assert_contains "test cleanup: process snapshot file is private under umask 000" \
  "file=600" "$(<"$ps_security_result")"
_assert_file_content "test cleanup: planted symlink target remains unchanged" \
  "unchanged" "$ps_security_victim"
rm -rf "$ps_security_root"

suite_cleanup_base=$(_tmpdir)
suite_cleanup_result="$suite_cleanup_base/normal-result"
suite_cleanup_root_file="$suite_cleanup_base/normal-root"
suite_cleanup_fixture_file="$suite_cleanup_base/normal-fixture"
TMPDIR="$suite_cleanup_base" bash -c '
  set -euo pipefail
  umask 000
  . "$1"
  fixture=$(_tmpdir)
  printf "%s\n" "$TEST_SUITE_TMP_ROOT" >"$2"
  printf "%s\n" "$fixture" >"$3"
  if stat -c "%a" "$TEST_SUITE_TMP_ROOT" >"$4.root" 2>/dev/null; then :; else
    stat -f "%Lp" "$TEST_SUITE_TMP_ROOT" >"$4.root"
  fi
  if stat -c "%a" "$fixture" >"$4.fixture" 2>/dev/null; then :; else
    stat -f "%Lp" "$fixture" >"$4.fixture"
  fi
  if stat -c "%a" "$TEST_PID_LEDGER" >"$4.ledger" 2>/dev/null; then :; else
    stat -f "%Lp" "$TEST_PID_LEDGER" >"$4.ledger"
  fi
' bash "$SCRIPT_DIR/test-helpers.sh" "$suite_cleanup_root_file" \
  "$suite_cleanup_fixture_file" "$suite_cleanup_result"
suite_cleanup_root=$(<"$suite_cleanup_root_file")
suite_cleanup_fixture=$(<"$suite_cleanup_fixture_file")
_assert_file_content "test cleanup: suite root is private under umask 000" \
  "700" "$suite_cleanup_result.root"
_assert_file_content "test cleanup: fixture is private under umask 000" \
  "700" "$suite_cleanup_result.fixture"
_assert_file_content "test cleanup: process ledger is private under umask 000" \
  "700" "$suite_cleanup_result.ledger"
_assert_file_missing "test cleanup: normal exit removes the exact suite root" \
  "$suite_cleanup_root"
_assert_file_missing "test cleanup: normal exit removes suite fixtures" \
  "$suite_cleanup_fixture"

suite_colon_base="$suite_cleanup_base/tmp:parent"
mkdir "$suite_colon_base"
suite_colon_status=0
suite_colon_output=$(TMPDIR="$suite_colon_base" bash -c '
  set -euo pipefail
  . "$1"
  mock_bin=$(_tmpdir)
  printf "#!/bin/sh\necho owned\n" >"$mock_bin/ds-test-path-probe"
  chmod +x "$mock_bin/ds-test-path-probe"
  PATH="$mock_bin:$PATH" ds-test-path-probe
' bash "$SCRIPT_DIR/test-helpers.sh" 2>&1) || suite_colon_status=$?
_assert_exit "test fixtures: colon in TMPDIR still permits mock PATH lookup" \
  0 "$suite_colon_status"
_assert_eq "test fixtures: colon in TMPDIR selects the invocation-owned tool" \
  "owned" "$suite_colon_output"

suite_git_checkout="$suite_cleanup_base/git-fixture"
suite_git_global="$suite_cleanup_base/gitconfig"
printf '[ds-test]\n\tglobal = inherited\n' >"$suite_git_global"
suite_git_status=0
suite_git_output=$(
  GIT_DIR="$suite_cleanup_base/unwanted.git" GIT_WORK_TREE="$suite_cleanup_base" \
    GIT_CONFIG_GLOBAL="$suite_git_global" GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0=ds-test.injected GIT_CONFIG_VALUE_0=inherited bash -c '
    set -euo pipefail
    . "$1"
    git init --quiet --initial-branch=main --template="" "$2"
    git -C "$2" rev-parse --show-toplevel
    for name in ds-test.injected ds-test.global; do
      status=0
      git -C "$2" config --get "$name" || status=$?
      [[ "$status" == 1 ]] || exit 1
    done
  ' bash "$SCRIPT_DIR/test-helpers.sh" "$suite_git_checkout" 2>&1
) || suite_git_status=$?
_assert_exit "test fixtures: inherited Git selectors and config do not reach a fixture" \
  0 "$suite_git_status"
_assert_eq "test fixtures: Git uses the requested checkout" \
  "$(cd -P -- "$suite_cleanup_base" && pwd -P)/git-fixture" "$suite_git_output"

suite_planted_victim="$suite_cleanup_base/planted-victim"
suite_planted_root="$suite_cleanup_base/ds-test-suite.planted"
suite_planted_result="$suite_cleanup_base/planted-result"
printf 'unchanged\n' >"$suite_planted_victim"
ln -s "$suite_planted_victim" "$suite_planted_root"
TMPDIR="$suite_cleanup_base" \
  DS_TEST_SUITE_TMP_ROOT_CANDIDATE="$suite_planted_root" \
  bash -c '
    set -euo pipefail
    . "$1"
    fixture_link="$TEST_SUITE_TMP_ROOT/fixture.planted"
    ln -s "$2" "$fixture_link"
    TEST_TMPDIR_CANDIDATE="$fixture_link"
    fixture=$(_tmpdir)
    printf "root=%s\nfixture=%s\n" "$TEST_SUITE_TMP_ROOT" "$fixture" >"$3"
  ' bash "$SCRIPT_DIR/test-helpers.sh" "$suite_planted_victim" \
  "$suite_planted_result"
_assert_not_contains "test cleanup: suite root ignores a planted candidate" \
  "root=$suite_planted_root" "$(<"$suite_planted_result")"
_assert_not_contains "test cleanup: fixture ignores a planted candidate" \
  "fixture=$suite_planted_root/fixture.planted" "$(<"$suite_planted_result")"
_assert_file_content "test cleanup: planted suite paths preserve their target" \
  "unchanged" "$suite_planted_victim"

suite_signal_root_file="$suite_cleanup_base/signal-root"
suite_signal_child_file="$suite_cleanup_base/signal-child"
TMPDIR="$suite_cleanup_base" bash -c '
  set -euo pipefail
  . "$1"
  sleep 86400 &
  child=$!
  read -r weekday month day clock year extra \
    < <(LC_ALL=C ps -o lstart= -p "$child")
  printf "%s %s %s %s %s\n" \
    "$weekday" "$month" "$day" "$clock" "$year" \
    >"$DS_TEST_PID_LEDGER/$child"
  chmod 600 "$DS_TEST_PID_LEDGER/$child"
  printf "%s\n" "$TEST_SUITE_TMP_ROOT" >"$2"
  printf "%s\n" "$child" >"$3"
  while :; do sleep 1; done
' bash "$SCRIPT_DIR/test-helpers.sh" "$suite_signal_root_file" \
  "$suite_signal_child_file" &
suite_signal_probe=$!
_track_test_pid "$suite_signal_probe"
for ((suite_signal_attempt = 0; suite_signal_attempt < 500; suite_signal_attempt++)); do
  [[ -s "$suite_signal_root_file" && -s "$suite_signal_child_file" ]] && break
  sleep 0.01
done
suite_signal_root=$(<"$suite_signal_root_file")
suite_signal_child=$(<"$suite_signal_child_file")
# shellcheck disable=SC2218 # A later audit double must not shadow this signal.
command kill -TERM "$suite_signal_probe"
set +e
wait "$suite_signal_probe"
suite_signal_rc=$?
set -e
_assert_exit "test cleanup: TERM cleanup preserves conventional status" \
  143 "$suite_signal_rc"
_assert_file_missing "test cleanup: TERM removes the exact suite root" \
  "$suite_signal_root"
if kill -0 "$suite_signal_child" 2>/dev/null; then
  _fail "test cleanup: TERM removes its tracked child"
else
  _pass "test cleanup: TERM removes its tracked child"
fi

hosted_signal_root_file="$suite_cleanup_base/hosted-root"
hosted_signal_pid_file="$suite_cleanup_base/hosted-pid"
hosted_signal_sleep_file="$suite_cleanup_base/hosted-sleep"
hosted_signal_replacement_file="$suite_cleanup_base/hosted-replacement"
TMPDIR="$suite_cleanup_base" bash -c '
  set -euo pipefail
  . "$1"
  record_pid() {
    local pid="$1" weekday month day clock year extra
    read -r weekday month day clock year extra \
      < <(LC_ALL=C ps -o lstart= -p "$pid")
    printf "%s %s %s %s %s\n" \
      "$weekday" "$month" "$day" "$clock" "$year" \
      >"$DS_TEST_PID_LEDGER/$pid"
    chmod 600 "$DS_TEST_PID_LEDGER/$pid"
  }
  bash -c '\''
    first=1
    while :; do
      sleep 86400 &
      child=$!
      if ((first)); then
        printf "%s\n" "$child" >"$1"
        first=0
      else
        printf "%s\n" "$child" >"$2"
      fi
      wait "$child" || true
    done
  '\'' bash "$4" "$5" &
  hosted=$!
  record_pid "$hosted"
  deadline=$((SECONDS + 20))
  while [[ ! -s "$4" && $SECONDS -lt $deadline ]]; do sleep 0.01; done
  sleep_pid=$(<"$4")
  record_pid "$sleep_pid"
  printf "%s\n" "$TEST_SUITE_TMP_ROOT" >"$2"
  printf "%s\n" "$hosted" >"$3"
  while :; do sleep 1; done
' bash "$SCRIPT_DIR/test-helpers.sh" "$hosted_signal_root_file" \
  "$hosted_signal_pid_file" "$hosted_signal_sleep_file" \
  "$hosted_signal_replacement_file" &
hosted_signal_probe=$!
_track_test_pid "$hosted_signal_probe"
hosted_signal_deadline=$((SECONDS + 20))
while [[ (! -s "$hosted_signal_root_file" || ! -s "$hosted_signal_pid_file" ||
  ! -s "$hosted_signal_sleep_file") && $SECONDS -lt $hosted_signal_deadline ]]; do
  sleep 0.01
done
hosted_signal_root=$(<"$hosted_signal_root_file")
hosted_signal_pid=$(<"$hosted_signal_pid_file")
hosted_signal_sleep=$(<"$hosted_signal_sleep_file")
hosted_signal_pid_identity=""
hosted_signal_sleep_identity=""
_test_pid_identity "$hosted_signal_pid" hosted_signal_pid_identity
_test_pid_identity "$hosted_signal_sleep" hosted_signal_sleep_identity
# shellcheck disable=SC2218 # A later audit double must not shadow this signal.
command kill -KILL "$hosted_signal_sleep"
hosted_signal_deadline=$((SECONDS + 20))
while [[ ! -s "$hosted_signal_replacement_file" &&
  $SECONDS -lt $hosted_signal_deadline ]]; do
  sleep 0.01
done
hosted_signal_replacement=$(<"$hosted_signal_replacement_file")
hosted_signal_replacement_identity=""
_test_pid_identity "$hosted_signal_replacement" hosted_signal_replacement_identity
# shellcheck disable=SC2218 # A later audit double must not shadow this signal.
command kill -TERM "$hosted_signal_probe"
set +e
wait "$hosted_signal_probe"
hosted_signal_rc=$?
set -e
_assert_exit "test cleanup: TERM cleanup with a hosted descendant preserves status" \
  143 "$hosted_signal_rc"
_assert_file_missing "test cleanup: hosted TERM removes the exact suite root" \
  "$hosted_signal_root"
if _wait_for_test_pid_exit "$hosted_signal_pid" "$hosted_signal_pid_identity" &&
  _wait_for_test_pid_exit "$hosted_signal_sleep" "$hosted_signal_sleep_identity" &&
  _wait_for_test_pid_exit \
    "$hosted_signal_replacement" "$hosted_signal_replacement_identity"; then
  _pass "test cleanup: hosted TERM removes the parent and replacement child"
else
  _fail "test cleanup: hosted TERM removes the parent and replacement child"
fi
rm -rf "$suite_cleanup_base"
