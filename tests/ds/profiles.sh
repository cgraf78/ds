# shellcheck shell=bash
# shellcheck disable=SC2317
: "${_ds_test_dir:?Run bash tests/ds-test}"

# ---------------------------------------------------------------------------
# Tests: Discovery contracts
# ---------------------------------------------------------------------------

echo "=== Discovery contracts ==="

_contract_root=$(_tmpdir)
_contract_conf="$_contract_root/conf"
_contract_lib="$_contract_root/lib"
mkdir -p "$_contract_conf" "$_contract_lib"
touch \
  "$_contract_conf/connect.conf" \
  "$_contract_conf/profile.conf" \
  "$_contract_conf/profile-dev.sh" \
  "$_contract_conf/share-upterm.sh" \
  "$_contract_lib/connect.conf" \
  "$_contract_lib/profile-dev.sh" \
  "$_contract_lib/profile-lib.sh" \
  "$_contract_lib/profile-extra.conf" \
  "$_contract_lib/share-upterm.sh" \
  "$_contract_lib/share-local.sh"

_saved_conf_dir="$CONF_DIR"
_saved_lib_dir="${DS_LIB_DIR:-}"
CONF_DIR="$_contract_conf"
DS_LIB_DIR="$_contract_lib"

_contract_connect=$(_connect_config_files | sed "s|$_contract_root|ROOT|g" | paste -sd '|' -)
_contract_profile_scripts=$(_profile_script_files | sed "s|$_contract_root|ROOT|g" | paste -sd '|' -)
_contract_profile_configs=$(_profile_config_files | sed "s|$_contract_root|ROOT|g" | paste -sd '|' -)
_contract_share_backends=$(_share_backend_files | sed "s|$_contract_root|ROOT|g" | paste -sd '|' -)

cat >"$_contract_conf/connect.conf" <<'EOF'
shared-user ssh
EOF
cat >"$_contract_lib/connect.conf" <<'EOF'
shared-lib et
EOF
_reset_lookup_contract() {
  CONNECT="ssh"
}
_reset_lookup_contract
lookup_host "shared-lib"
_contract_lib_connect="$CONNECT"
_reset_lookup_contract
lookup_host "shared-user"
_contract_user_connect="$CONNECT"

CONF_DIR="$_saved_conf_dir"
DS_LIB_DIR="$_saved_lib_dir"
unset _saved_conf_dir _saved_lib_dir

_assert_eq "connect configs are additive across user and bundled dirs" \
  "ROOT/conf/connect.conf|ROOT/lib/connect.conf" "$_contract_connect"
_assert_eq "profile scripts let user config override bundled files by basename" \
  "ROOT/conf/profile-dev.sh|ROOT/lib/profile-lib.sh" "$_contract_profile_scripts"
_assert_eq "profile data configs use the shared profile*.conf contract" \
  "ROOT/conf/profile.conf|ROOT/lib/profile-extra.conf" "$_contract_profile_configs"
_assert_eq "share backends let user config override bundled files by basename" \
  "ROOT/conf/share-upterm.sh|ROOT/lib/share-local.sh" "$_contract_share_backends"
_assert_eq "lookup_host reads bundled connect configs with matching basenames" "et" "$_contract_lib_connect"
_assert_eq "lookup_host keeps user connect configs first" "ssh" "$_contract_user_connect"

_saved_conf_dir="$CONF_DIR"
_saved_lib_dir="${DS_LIB_DIR:-}"
_empty_contract_root=$(_tmpdir)
CONF_DIR="$_empty_contract_root/conf"
DS_LIB_DIR="$_empty_contract_root/lib"
mkdir -p "$CONF_DIR" "$DS_LIB_DIR"
_empty_profile_scripts=$(_profile_script_files)
_empty_profile_scripts_rc=$?
_assert_eq "plugin discovery emits no blank record when empty" "" "$_empty_profile_scripts"
_assert_eq "plugin discovery treats empty results as success" "0" "$_empty_profile_scripts_rc"
CONF_DIR="$_saved_conf_dir"
DS_LIB_DIR="$_saved_lib_dir"
unset _saved_conf_dir _saved_lib_dir

# ---------------------------------------------------------------------------
# Tests: Host config lookup
# ---------------------------------------------------------------------------

echo ""
echo "=== Host config lookup ==="

cat >"$CONF_DIR/connect.conf" <<'EOF'
# hostname    connect
desktop        -
fileserver           autossh
EOF

_reset_lookup
lookup_host "desktop"
_assert_eq "desktop: connect method" "-" "$CONNECT"

_reset_lookup
lookup_host "fileserver"
_assert_eq "fileserver: connect method" "autossh" "$CONNECT"

# Unknown host returns failure, doesn't change globals
_reset_lookup
if lookup_host "unknown-host"; then
  _fail "unknown host should return 1"
else
  _pass "unknown host returns 1"
fi
_assert_eq "unknown host: connect unchanged" "ssh" "$CONNECT"

# Glob pattern matching in connect config
cat >"$CONF_DIR/connect-work.conf" <<'EOF'
dev*          et
mydevbox      autossh
EOF

_reset_lookup
lookup_host "dev2"
_assert_eq "glob dev*: connect" "et" "$CONNECT"

# First match wins (dev* before mydevbox in file order, but mydevbox is
# in a separate file — connect.conf is searched before connect-work.conf)
_reset_lookup
lookup_host "mydevbox"
_assert_eq "mydevbox: connect (connect-work.conf)" "autossh" "$CONNECT"

# Multiple connect.conf files are searched (additive)
_reset_lookup
lookup_host "desktop"
_assert_eq "desktop still found with connect-work.conf present" "-" "$CONNECT"

rm -f "$CONF_DIR/connect-work.conf"

# No connect.conf files at all
rm -f "$CONF_DIR/connect.conf"
_reset_lookup
if lookup_host "anyhost"; then
  _fail "no connect.conf files should return 1"
else
  _pass "no connect.conf files returns 1"
fi

# Restore connect.conf for remaining tests
cat >"$CONF_DIR/connect.conf" <<'EOF'
# hostname    connect
desktop        -
fileserver           autossh
server1       ssh
EOF

# ---------------------------------------------------------------------------
# Tests: Profile discovery
# ---------------------------------------------------------------------------

echo ""
echo "=== Profile discovery ==="

result=$(_profiles)
_assert_contains "discovers ds profile" "ds" "$result"
_assert_contains "discovers dev profile" "dev" "$result"
_assert_contains "discovers web profile" "web" "$result"

# ---------------------------------------------------------------------------
# Tests: Profile resolution
# ---------------------------------------------------------------------------

echo ""
echo "=== Profile resolution ==="

# Empty SESSION defaults to "ds" with ds profile
SESSION="" PROFILE=""
_resolve_profile
_assert_eq "empty SESSION → SESSION=ds" "ds" "$SESSION"
_assert_eq "empty SESSION → PROFILE=ds" "ds" "$PROFILE"

# Exact profile match
SESSION="dev" PROFILE=""
_resolve_profile
_assert_eq "SESSION=dev → PROFILE=dev" "dev" "$PROFILE"
_assert_eq "SESSION=dev unchanged" "dev" "$SESSION"

SESSION="web" PROFILE=""
_resolve_profile
_assert_eq "SESSION=web → PROFILE=web" "web" "$PROFILE"

SESSION="ds" PROFILE=""
_resolve_profile
_assert_eq "SESSION=ds → PROFILE=ds" "ds" "$PROFILE"

# Profile-instance (dash-separated)
SESSION="dev-work" PROFILE=""
_resolve_profile
_assert_eq "dev-work → PROFILE=dev" "dev" "$PROFILE"
_assert_eq "dev-work SESSION preserved" "dev-work" "$SESSION"

SESSION="dev-frontend" PROFILE=""
_resolve_profile
_assert_eq "dev-frontend → PROFILE=dev" "dev" "$PROFILE"

SESSION="web-2" PROFILE=""
_resolve_profile
_assert_eq "web-2 → PROFILE=web" "web" "$PROFILE"

# Multiple dashes — split on first
SESSION="dev-my-project" PROFILE=""
_resolve_profile
_assert_eq "dev-my-project → PROFILE=dev" "dev" "$PROFILE"
_assert_eq "dev-my-project SESSION preserved" "dev-my-project" "$SESSION"

# Arbitrary name → ds profile
SESSION="foo" PROFILE=""
_resolve_profile
_assert_eq "foo → PROFILE=ds" "ds" "$PROFILE"
_assert_eq "foo SESSION preserved" "foo" "$SESSION"

SESSION="foo-bar" PROFILE=""
_resolve_profile
_assert_eq "foo-bar (no profile match) → PROFILE=ds" "ds" "$PROFILE"
_assert_eq "foo-bar SESSION preserved" "foo-bar" "$SESSION"

SESSION="myproject" PROFILE=""
_resolve_profile
_assert_eq "myproject → PROFILE=ds" "ds" "$PROFILE"
_assert_eq "myproject SESSION preserved" "myproject" "$SESSION"

# ---------------------------------------------------------------------------
# Tests: Data profiles (profile*.conf)
# ---------------------------------------------------------------------------

echo ""
echo "=== Data profiles ==="

cat >"$CONF_DIR/profile.conf" <<'CONF'
# name    window   command
argus     argus    argus
claude    claude   claude
notes     notes    nvim ~/notes
bare      bare
b@d       x        y
CONF
_load_data_profiles 2>/dev/null

result=$(_profiles)
_assert_contains "data profile: argus discovered" "argus" "$result"
_assert_contains "data profile: claude discovered" "claude" "$result"
_assert_contains "data profile: notes discovered" "notes" "$result"

if declare -f "_profile_b@d" &>/dev/null; then
  _fail "data profile: unsafe name rejected"
else
  _pass "data profile: unsafe name rejected"
fi

# Data profiles flow through normal resolution, including instance splitting.
SESSION="argus" PROFILE=""
_resolve_profile
_assert_eq "data profile: argus resolves" "argus" "$PROFILE"
SESSION="argus-foo" PROFILE=""
_resolve_profile
_assert_eq "data profile: argus-foo → PROFILE=argus" "argus" "$PROFILE"
_assert_eq "data profile: argus-foo SESSION preserved" "argus-foo" "$SESSION"

# Running a data profile renames window 1 and sends the command.
_reset_tmux_log
_profile_argus "ds"
log=$(_tmux_log)
_assert_contains "data profile: renames window" "rename-window -t ds:1 argus" "$log"
_assert_contains "data profile: sends command" "send-keys -t ds:1 argus C-m" "$log"

# Multi-word commands survive as the trailing remainder of the row.
_reset_tmux_log
_profile_notes "ds"
log=$(_tmux_log)
_assert_contains "data profile: multi-word command preserved" \
  "send-keys -t ds:1 nvim ~/notes C-m" "$log"

# A row with no command renames but sends nothing.
_reset_tmux_log
_profile_bare "ds"
log=$(_tmux_log)
_assert_contains "data profile: window-only renames" "rename-window -t ds:1 bare" "$log"
_assert_not_contains "data profile: window-only sends nothing" "send-keys" "$log"

# bin/ds synthesizes .conf wrappers before sourcing .sh profiles, so a custom
# profile-<name>.sh always overrides a data row. Model that order here.
cat >"$CONF_DIR/profile-argus.sh" <<'PROFILE'
_profile_argus() { tmux send-keys -t "$1:1" "argus_from_sh" C-m; }
PROFILE
# shellcheck source=/dev/null
. "$CONF_DIR/profile-argus.sh"
_reset_tmux_log
_profile_argus "ds"
log=$(_tmux_log)
_assert_contains "data profile: later .sh definition overrides .conf" "argus_from_sh" "$log"
rm -f "$CONF_DIR/profile.conf" "$CONF_DIR/profile-argus.sh"

# ---------------------------------------------------------------------------
# Tests: checked-in examples are executable consumer contracts
# ---------------------------------------------------------------------------

echo ""
echo "=== Checked-in examples ==="

example_dir="$SCRIPT_DIR/../examples"
if [[ -f "$example_dir/profile-workspace.sh" ]]; then
  # shellcheck source=../../examples/profile-workspace.sh
  . "$example_dir/profile-workspace.sh"
  _reset_tmux_log
  DS_WORKSPACE_DIR="$TEST_HOME/workspace with spaces" \
    _profile_workspace "example-session"
  log=$(_tmux_log)
  printf -v example_cd 'cd %q' "$TEST_HOME/workspace with spaces"
  _assert_contains "example profile: renames the first window" \
    "rename-window -t example-session:1 editor" "$log"
  _assert_contains "example profile: quotes its working directory" \
    "send-keys -t example-session:1 $example_cd C-m" "$log"
  _assert_contains "example profile: creates a shell pane in the workspace" \
    "split-window -h -t example-session:1 -c $TEST_HOME/workspace with spaces" "$log"
  _assert_contains "example profile: creates a second workspace window" \
    "new-window -d -t example-session -n shell -c $TEST_HOME/workspace with spaces" "$log"
else
  _fail "example profile: profile-workspace.sh exists"
fi

saved_conf_dir="$CONF_DIR"
saved_lib_dir="${DS_LIB_DIR:-}"
CONF_DIR="$example_dir"
DS_LIB_DIR=""

_reset_lookup
lookup_host "example-box"
_assert_eq "example connect config: glob selects the public SSH transport" \
  "ssh" "$CONNECT"
_reset_lookup
lookup_host "local-example"
_assert_eq "example connect config: local host disables transport" "-" "$CONNECT"

_load_data_profiles
_reset_tmux_log
_profile_editor "example-session"
log=$(_tmux_log)
_assert_contains "example data profile: renames the first window" \
  "rename-window -t example-session:1 editor" "$log"
# shellcheck disable=SC2016 # Assert the literal expansion deferred to the pane shell.
_assert_contains "example data profile: preserves the runtime editor command" \
  'send-keys -t example-session:1 ${EDITOR:-vi} . C-m' "$log"

DS_UPTERM_HOST=""
DS_UPTERM_SHARE_TTL=""
_share_load_config
_assert_eq "example share config: uses Upterm's public service" \
  "uptermd.upterm.dev:22" "$DS_UPTERM_HOST"
_assert_eq "example share config: supplies a bounded lifetime" \
  "3600" "$DS_UPTERM_SHARE_TTL"

CONF_DIR="$saved_conf_dir"
DS_LIB_DIR="$saved_lib_dir"
unset saved_conf_dir saved_lib_dir example_dir example_cd

# ---------------------------------------------------------------------------
# Tests: bundled dev/chat profiles quote the cd target
# ---------------------------------------------------------------------------
# Regression: `cd '$dir'` produced an unbalanced command when DS_DEV_DIR /
# DS_CHAT_DIR contained an apostrophe (or other shell specials). The keystroke
# must be %q-quoted so it always forms a valid `cd`.
# shellcheck source=../../lib/plugins/profile-dev.sh
. "$SCRIPT_DIR/../lib/plugins/profile-dev.sh"
# shellcheck source=../../lib/plugins/profile-chat.sh
. "$SCRIPT_DIR/../lib/plugins/profile-chat.sh"

_tricky_dir="/tmp/it's a dir"
_expected_cd="cd $(printf '%q' "$_tricky_dir")"

_reset_tmux_log
DS_DEV_DIR="$_tricky_dir" DS_DEV_CHATBOT="" _profile_dev "ds"
log=$(_tmux_log)
_assert_contains "profile dev: cd target is shell-quoted" "$_expected_cd" "$log"
_assert_not_contains "profile dev: no unbalanced single-quote cd" \
  "cd '$_tricky_dir'" "$log"

_reset_tmux_log
DS_CHAT_DIR="$_tricky_dir" DS_CHAT_CHATBOT="" _profile_chat "ds"
log=$(_tmux_log)
_assert_contains "profile chat: cd target is shell-quoted" "$_expected_cd" "$log"
_assert_not_contains "profile chat: no unbalanced single-quote cd" \
  "cd '$_tricky_dir'" "$log"

# ---------------------------------------------------------------------------
# Tests: Session target resolution
# ---------------------------------------------------------------------------

echo ""
echo "=== Session target resolution ==="

# Explicit session — passes through
SESSION="dev" HOST=""
_resolve_session_target
_assert_eq "explicit SESSION preserved" "dev" "$SESSION"

# Remote without session → error
result=$( (
  SESSION="" HOST="myhost"
  _resolve_session_target
) 2>&1 || true)
_assert_contains "remote without session errors" "session name required for remote" "$result"

# No session, no host, no tmux → error
# shellcheck disable=SC2030  # intentional — TMUX set in subshell for isolation
result=$( (
  SESSION="" HOST="" TMUX=""
  _resolve_session_target
) 2>&1 || true)
_assert_contains "no session, no tmux errors" "not inside tmux" "$result"

# Inside tmux, no session → defaults to current session
# shellcheck disable=SC2031  # intentional — TMUX set independently of subshell above
export TMUX="/tmp/tmux-test/default,12345,0"
export MOCK_CURRENT_SESSION="dev-work"
# shellcheck disable=SC2034 # Sourced ds functions read this global.
SESSION="" HOST=""
_resolve_session_target
_assert_eq "tmux default: resolves to current session" "dev-work" "$SESSION"
unset TMUX MOCK_CURRENT_SESSION
