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
  "$_contract_conf/share-upterm.sh" \
  "$_contract_lib/connect.conf" \
  "$_contract_lib/share-upterm.sh" \
  "$_contract_lib/share-local.sh"

_saved_conf_dir="$CONF_DIR"
_saved_lib_dir="${DS_LIB_DIR:-}"
CONF_DIR="$_contract_conf"
DS_LIB_DIR="$_contract_lib"

_contract_connect=$(_connect_config_files | sed "s|$_contract_root|ROOT|g" | paste -sd '|' -)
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
_empty_share_backends=$(_share_backend_files)
_empty_share_backends_rc=$?
_assert_eq "plugin discovery emits no blank record when empty" "" "$_empty_share_backends"
_assert_eq "plugin discovery treats empty results as success" "0" "$_empty_share_backends_rc"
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
# Tests: checked-in examples are executable consumer contracts
# ---------------------------------------------------------------------------

echo ""
echo "=== Checked-in examples ==="

example_dir="$SCRIPT_DIR/../examples"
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

DS_UPTERM_HOST=""
DS_UPTERM_SHARE_TTL=""
_share_load_config
_assert_eq "example share config: uses Upterm's public service" \
  "uptermd.upterm.dev:22" "$DS_UPTERM_HOST"
_assert_eq "example share config: supplies a bounded lifetime" \
  "3600" "$DS_UPTERM_SHARE_TTL"

CONF_DIR="$saved_conf_dir"
DS_LIB_DIR="$saved_lib_dir"
unset saved_conf_dir saved_lib_dir example_dir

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
