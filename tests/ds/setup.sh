# shellcheck shell=bash
# shellcheck disable=SC2317
: "${_ds_test_dir:?Run bash tests/ds-test}"

# shellcheck disable=SC2034 # Suites use these paths after installing mocks.
{
  REAL_ZSH=$(command -v zsh || true)
  REAL_PYTHON3=$(command -v python3 || true)
  REAL_SSH_KEYGEN=$(command -v ssh-keygen || true)
  REAL_TMUX=$(command -v tmux || true)
}

# shellcheck source=../test-helpers.sh
. "$SCRIPT_DIR/test-helpers.sh"

# ---------------------------------------------------------------------------
# Setup: override HOME, source ds for internal functions
# ---------------------------------------------------------------------------

TEST_HOME=$(_tmpdir)
export HOME="$TEST_HOME"
unset XDG_CONFIG_HOME
unset XDG_STATE_HOME
unset DOTFILES_MUX HERDR_ENV HERDR_PANE_ID HERDR_SESSION HERDR_SOCKET_PATH
# The caller's agent must not steer these tests: the agent link has its own
# suite (agent-link-test), which runs with controlled agents.
unset SSH_AUTH_SOCK
export DS_AGENT_LINK=off
export CONF_DIR="$TEST_HOME/.config/ds"
mkdir -p "$CONF_DIR"

# Create a minimal profile for testing
cat >"$CONF_DIR/profile-dev.sh" <<'PROFILE'
_profile_dev() {
    local session="$1"
    : # no-op for testing
}
PROFILE

cat >"$CONF_DIR/profile-web.sh" <<'PROFILE'
_profile_web() {
    local session="$1"
    : # no-op for testing
}
PROFILE

export DS_SOURCED=1
export DS_UPTERM_PRIVATE_KEY="$TEST_HOME/.ssh/test_upterm_key"
mkdir -p "$TEST_HOME/.ssh"
printf 'dummy' >"$DS_UPTERM_PRIVATE_KEY"
# shellcheck source=../../bin/ds
. "$SCRIPT_DIR/../bin/ds"
_epoch_seconds() {
  printf '%s\n' "${MOCK_NOW:-1234567890}"
}
# Install and load the upterm share backend for sharing tests
cp "$SCRIPT_DIR/../lib/plugins/share-upterm.sh" "$CONF_DIR/"
# shellcheck source=/dev/null
. "$CONF_DIR/share-upterm.sh"

# Create a mock tmux in a temp bin dir and prepend to PATH
MOCK_BIN=$(_tmpdir)
TMUX_LOG="$MOCK_BIN/tmux.log"

cat >"$MOCK_BIN/tmux" <<'MOCK'
#!/usr/bin/env bash
# Mock tmux that logs calls and simulates responses
args=("$@")
if [[ "${args[0]:-}" == -u ]]; then
    args=("${args[@]:1}")
fi
mock_identity_prefix="12:${MOCK_TMUX_START_TIME:-1234567890}"

if [[ "${args[0]:-}" == if-shell && "${args[2]:-}" != -t ]]; then
    [[ "${args[2]:-}" == "#{==:#{pid}:#{start_time},$mock_identity_prefix}" ]] || exit 1
elif [[ "${args[0]:-}" == if-shell ]]; then
    guarded="${args[5]:-}"
    case "${guarded%% *}" in
        set-environment|set-option|set-hook|set-window-option|rename-window|split-window|new-window|select-window|send-keys)
            [[ "${args[4]}" == "#{==:#{pid}:#{start_time}:#{session_id},$mock_identity_prefix:${args[3]}}" ]] || exit 1
            # Setup assertions inspect effective argv. Check the mock guard,
            # then decode only literal argv words in the synthetic command.
            # Attach and kill keep their raw guard in the command log.
            word_re="[a-zA-Z0-9_@.:+-]+|'[^']*'(\\\\''[^']*')*"
            command_re="^($word_re)( ($word_re))*$"
            [[ "$guarded" =~ $command_re ]] || exit 1
            eval "set -- $guarded"
            exec "$0" "$@"
            ;;
    esac
fi
echo "tmux $*" >> "${TMUX_LOG:-/dev/null}"

mock_inventory() {
    local name id marker n=1
    if [[ -n "${MOCK_TMUX_SESSION_ROWS+x}" ]]; then
        printf '%s\n' "$MOCK_TMUX_SESSION_ROWS"
        return
    fi
    marker="${MOCK_DS_STATUS_LABELS_MARKER:-}"
    if [[ -n "${MOCK_DS_STATUS_LABELS_STATE_FILE:-}" &&
        -f "$MOCK_DS_STATUS_LABELS_STATE_FILE" ]]; then
        marker=$(<"$MOCK_DS_STATUS_LABELS_STATE_FILE")
    fi
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        id="${MOCK_TMUX_SESSION_ID:-\$$n}"
        printf '%s\t%s\t%s\n' "$name" "$id" "$marker"
        n=$((n + 1))
    done < <(
        if [[ -n "${MOCK_TMUX_LS:-}" ]]; then
            printf '%s\n' "$MOCK_TMUX_LS"
        else
            for name in ${MOCK_SESSIONS:-}; do
                printf '%s\n' "$name"
            done
        fi
        if [[ -n "${MOCK_TMUX_RACE_WINNER_FILE:-}" && -f "$MOCK_TMUX_RACE_WINNER_FILE" ]]; then
            cat "$MOCK_TMUX_RACE_WINNER_FILE"
        fi
    )
}

mock_name() {
    if [[ "$1" == \$* ]]; then
        local name id marker
        while IFS=$'\t' read -r name id marker; do
            if [[ "$id" == "$1" ]]; then
                printf '%s\n' "$name"
                return
            fi
        done < <(mock_inventory)
    fi
    printf '%s\n' "${1#=}"
}

mock_inventory_rows() {
    local name id marker fresh
    while IFS=$'\t' read -r name id marker; do
        [[ -n "$name" ]] || continue
        fresh=0
        [[ "$marker" == "1:$id" ]] && fresh=1
        printf '%s:%s\t%s\t3 windows (detached)\t%s\n' "$mock_identity_prefix" "$id" "$fresh" "$name"
    done < <(mock_inventory)
}

if [[ -n "${MOCK_TMUX_SERVER_FILE:-}" &&
    ! -f "$MOCK_TMUX_SERVER_FILE" && "${args[0]:-}" != "new-session" ]]; then
    exit 1
fi
case "${args[0]:-}" in
    has-session)
        # Check MOCK_SESSIONS for existence
        session="${args[2]#=}"  # strip = prefix
        if [[ " ${MOCK_SESSIONS:-} " == *" $session "* ]]; then
            exit 0
        else
            exit 1
        fi
        ;;
    list-sessions)
        if [[ "${args[2]:-}" == '#{pid}:#{start_time}:#{session_id}'$'\t'* ]]; then
            mock_inventory_rows
            exit 0
        fi
        for _arg in "${args[@]}"; do
            if [[ "$_arg" == *'#{@ds_managed}'* || "$_arg" == *'#{@ds_shell}'* ]]; then
                _opt_session_id="${MOCK_TMUX_SESSION_ID:-}"
                [[ -n "$_opt_session_id" ]] || _opt_session_id='$1'
                _opt_marker="${MOCK_DS_STATUS_LABELS_MARKER:-}"
                if [[ -n "${MOCK_DS_STATUS_LABELS_STATE_FILE:-}" &&
                    -f "$MOCK_DS_STATUS_LABELS_STATE_FILE" ]]; then
                    _opt_marker=$(<"$MOCK_DS_STATUS_LABELS_STATE_FILE")
                fi
                for _session_name in ${MOCK_SESSIONS:-}; do
                    _line="$_arg"
                    _line="${_line//'#{session_name}'/$_session_name}"
                    _line="${_line//'#{session_id}'/$_opt_session_id}"
                    _line="${_line//'#{@ds_status_labels_version}'/$_opt_marker}"
                    if [[ " ${MOCK_DS_OPTION_MANAGED:-} " == *" $_session_name "* ]]; then
                        _line="${_line//'#{@ds_managed}'/1}"
                        _line="${_line//'#{@ds_shell}'/${MOCK_DS_SHELL_NAME:-bash}}"
                    else
                        _line="${_line//'#{@ds_managed}'}"
                        _line="${_line//'#{@ds_shell}'}"
                    fi
                    printf '%s\n' "$_line"
                done
                exit 0
            fi
        done
        for _arg in "${args[@]}"; do
            if [[ "$_arg" == '#{session_name}' ]]; then
                mock_inventory | cut -f1
                exit 0
            fi
        done
        if [[ -n "${MOCK_TMUX_SESSION_ROWS+x}" ]]; then
            printf '%s\n' "$MOCK_TMUX_SESSION_ROWS"
            exit 0
        fi
        _session_id="${MOCK_TMUX_SESSION_ID:-}"
        [[ -n "$_session_id" ]] || _session_id='$1'
        _status_marker="${MOCK_DS_STATUS_LABELS_MARKER:-}"
        if [[ -n "${MOCK_DS_STATUS_LABELS_STATE_FILE:-}" &&
            -f "$MOCK_DS_STATUS_LABELS_STATE_FILE" ]]; then
            _status_marker=$(<"$MOCK_DS_STATUS_LABELS_STATE_FILE")
        fi
        for _session_name in ${MOCK_SESSIONS:-}; do
            printf '%s\t%s\t%s\n' "$_session_name" "$_session_id" \
                "$_status_marker"
        done
        if [[ -n "${MOCK_TMUX_RACE_WINNER_FILE:-}" &&
            -f "$MOCK_TMUX_RACE_WINNER_FILE" ]]; then
            while IFS= read -r _race_name || [[ -n "$_race_name" ]]; do
                [[ -n "$_race_name" ]] || continue
                printf '%s\t%s\t%s\n' "$_race_name" "$_session_id" \
                    "$_status_marker"
            done <"$MOCK_TMUX_RACE_WINNER_FILE"
        fi
        exit 0
        ;;
    ls)
        # Render the requested -F format per session so callers that ask for
        # combined fields (e.g. `_do_list`) get real name<TAB>info lines, while a
        # bare `#{session_name}` format still yields plain names.
        _ls_fmt=""
        for ((_i = 0; _i < ${#args[@]}; _i++)); do
            [[ "${args[_i]}" == "-F" ]] && _ls_fmt="${args[_i + 1]:-}"
        done
        if [[ -z "$_ls_fmt" ]]; then
            echo "${MOCK_TMUX_LS:-}" | grep -v '^$' || true
        else
            while IFS= read -r _s; do
                [[ -n "$_s" ]] || continue
                _line="$_ls_fmt"
                _line="${_line//'#{session_name}'/$_s}"
                _line="${_line//'#{session_windows}'/3}"
                _line="${_line//'#{?session_attached,attached,detached}'/detached}"
                if [[ " ${MOCK_DS_OPTION_MANAGED:-} " == *" $_s "* ]]; then
                    _line="${_line//'#{@ds_managed}'/1}"
                    _line="${_line//'#{@ds_shell}'/${MOCK_DS_SHELL_NAME:-bash}}"
                else
                    _line="${_line//'#{@ds_managed}'}"
                    _line="${_line//'#{@ds_shell}'}"
                fi
                echo "$_line"
            done < <(echo "${MOCK_TMUX_LS:-}" | grep -v '^$')
        fi
        ;;
    set-environment)
        # Track DS_MANAGED sessions: set-environment -t <session> DS_MANAGED 1
        if [[ "${args[3]:-}" == "DS_MANAGED" ]]; then
            export MOCK_DS_MANAGED="${MOCK_DS_MANAGED:-} ${args[2]}"
        fi
        exit 0
        ;;
    show-environment)
        # show-environment -t =<session> DS_MANAGED|DS_SHELL_NAME
        _se_name=$(mock_name "${args[2]}")
        if [[ "${args[3]:-}" == "DS_SHELL_NAME" &&
            " ${MOCK_DS_MANAGED:-} " == *" $_se_name "* ]]; then
            if [[ "${MOCK_DS_SHELL_UNSET:-0}" == "1" ]]; then
                echo "-DS_SHELL_NAME"
                exit 0
            fi
            echo "DS_SHELL_NAME=${MOCK_DS_SHELL_NAME:-bash}"
            exit 0
        fi
        if [[ " ${MOCK_DS_MANAGED:-} " == *" $_se_name "* ]]; then
            echo "DS_MANAGED=1"
            exit 0
        else
            exit 1
        fi
        ;;
    display-message)
        # Real tmux 3.6 answers display-message for `=session` targets with
        # empty output and rc 0. Emulate only when asked: most fixtures
        # predate the fix and rely on target-agnostic session-id answers.
        if [[ "${MOCK_TMUX_36_DISPLAY_EMPTY:-0}" == "1" ]]; then
            for _a in "${args[@]}"; do
                [[ "$_a" == =* ]] && exit 0
            done
        fi
        if [[ "${args[*]}" == *'#{pid}:#{start_time}:#{session_id}'$'\t'* ]]; then
            _current="${MOCK_CURRENT_SESSION:-ds}"
            _row=$(mock_inventory_rows | tail -n 1)
            _current_id="${MOCK_TMUX_SESSION_ID:-\$1}"
            [[ -z "$_row" ]] || _current_id="${_row%%$'\t'*}"
            printf '%s:%s\t0\t3 windows (detached)\t%s\n' "$mock_identity_prefix" "${_current_id##*:}" "$_current"
            exit 0
        fi
        if [[ "${args[*]}" == *'#{pid}:#{start_time}:#{session_id}'* ]]; then
            printf '%s:%s\n' "$mock_identity_prefix" "${args[3]:-\$1}"
            exit 0
        fi
        # Support session name query and info format
        for _a in "${args[@]}"; do
            if [[ "$_a" == '#{pid}:#{start_time}' ]]; then
                printf '%s\n' "$mock_identity_prefix"
                exit 0
            fi
            if [[ "$_a" == *'#{start_time}'* ]]; then
                echo "${MOCK_TMUX_START_TIME:-1234567890}"
                exit 0
            fi
            if [[ "$_a" == *'#{session_id}'* ]]; then
                echo "${MOCK_TMUX_SESSION_ID:-\$1}"
                exit 0
            fi
            if [[ "$_a" == *'#{session_name}'* ]]; then
                echo "${MOCK_CURRENT_SESSION:-ds}"
                exit 0
            fi
        done
        echo "1 windows (detached)"
        exit 0
        ;;
    list-windows)
        while IFS= read -r _w; do
            [[ -n "$_w" ]] || continue
            echo "$_w"
        done <<<"${MOCK_TMUX_WINDOWS:-%1}"
        exit 0
        ;;
    show-window-options)
        # tmux 3.6 has no -q flag here ("unknown flag -q"); reject it like
        # the real server so callers cannot regress to passing it.
        if [[ " ${args[*]} " == *" -q "* ]]; then
            echo "unknown flag -q" >&2
            exit 1
        fi
        if [[ " ${args[*]} " == *" pane-border-format"* ]]; then
            if [[ " ${args[*]} " == *" -v"* ]]; then
                echo "${MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT:-}"
            elif [[ "${MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT_SET:-0}" == "1" || -n "${MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT:-}" ]]; then
                echo "pane-border-format '${MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT:-}'"
            else
                :
            fi
            exit 0
        fi
        exit 0
        ;;
    show-options)
        if [[ " ${args[*]} " == *" @ds_managed"* ||
            " ${args[*]} " == *" @ds_shell"* ]]; then
            _se_opt_name=""
            for ((_i = 0; _i < ${#args[@]}; _i++)); do
                [[ "${args[_i]}" == "-t" ]] && _se_opt_name="${args[_i + 1]:-}"
            done
            # Real tmux answers empty rc 0 for `=` targets under the `-qv`
            # flags the code uses (verified on tmux 3.6b): never strip `=`
            # and answer, or a `=`-target regression stays invisible in
            # the call-count asserts (it would miss into env fallback).
            if [[ "$_se_opt_name" == =* ]]; then
                exit 0
            fi
            _se_opt_name=$(mock_name "$_se_opt_name")
            if [[ " ${MOCK_DS_OPTION_MANAGED:-} " == *" $_se_opt_name "* ]]; then
                if [[ " ${args[*]} " == *" @ds_shell"* ]]; then
                    echo "${MOCK_DS_SHELL_NAME:-bash}"
                else
                    echo "1"
                fi
            fi
            exit 0
        fi
        if [[ " ${args[*]} " == *" @tmux-tools-resurrect-auto-restore"* ]]; then
            echo "${MOCK_TMUX_TOOLS_AUTO_RESTORE:-}"
            exit 0
        fi
        if [[ " ${args[*]} " == *" @continuum-restore-max-delay"* ]]; then
            echo "${MOCK_CONTINUUM_RESTORE_MAX_DELAY:-}"
            exit 0
        fi
        if [[ " ${args[*]} " == *" @continuum-restore"* ]]; then
            echo "${MOCK_CONTINUUM_RESTORE:-}"
            exit 0
        fi
        if [[ " ${args[*]} " == *" @resurrect-dir"* ]]; then
            echo "${MOCK_RESURRECT_DIR:-}"
            exit 0
        fi
        if [[ " ${args[*]} " == *" @ds_resurrect_restored_at"* ]]; then
            if [[ -n "${MOCK_RESURRECT_MARKER_FILE:-}" &&
                -f "$MOCK_RESURRECT_MARKER_FILE" ]]; then
                cat "$MOCK_RESURRECT_MARKER_FILE"
            fi
            exit 0
        fi
        if [[ " ${args[*]} " == *" @ds_resurrect_restoring_at"* ]]; then
            if [[ -n "${MOCK_RESURRECT_BEGIN_FILE:-}" &&
                -f "$MOCK_RESURRECT_BEGIN_FILE" ]]; then
                cat "$MOCK_RESURRECT_BEGIN_FILE"
            fi
            exit 0
        fi
        if [[ " ${args[*]} " == *" status-left"* ]]; then
            if [[ " ${args[*]} " == *" -g"* ]]; then
                echo "${MOCK_TMUX_STATUS_LEFT:-[ #S ] }"
            elif [[ " ${args[*]} " == *" -v"* ]]; then
                echo "${MOCK_TMUX_LOCAL_STATUS_LEFT:-}"
            elif [[ "${MOCK_TMUX_LOCAL_STATUS_LEFT_SET:-0}" == "1" || -n "${MOCK_TMUX_LOCAL_STATUS_LEFT:-}" ]]; then
                echo "status-left '${MOCK_TMUX_LOCAL_STATUS_LEFT:-}'"
            else
                :
            fi
            exit 0
        fi
        if [[ " ${args[*]} " == *" pane-border-format"* ]]; then
            if [[ " ${args[*]} " == *" -g"* ]]; then
                _default_pane_border=' #{?@hostname_alias,#{@hostname_alias},#{host_short}}  #{pane_current_command} '
                echo "${MOCK_TMUX_PANE_BORDER_FORMAT:-$_default_pane_border}"
            elif [[ " ${args[*]} " == *" -v"* ]]; then
                echo "${MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT:-}"
            elif [[ "${MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT_SET:-0}" == "1" || -n "${MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT:-}" ]]; then
                echo "pane-border-format '${MOCK_TMUX_LOCAL_PANE_BORDER_FORMAT:-}'"
            else
                :
            fi
            exit 0
        fi
        exit 0
        ;;
    set-hook)
        [[ "${MOCK_TMUX_FAIL_SET_HOOK:-0}" == "1" ]] && exit 7
        exit 0
        ;;
    set-option)
        if [[ "${args[3]:-}" == "@ds_status_labels_version" &&
            -n "${MOCK_DS_STATUS_LABELS_STATE_FILE:-}" ]]; then
            [[ "${args[2]:-}" == "${MOCK_TMUX_SESSION_ID:-}" ]] || exit 1
            printf '%s\n' "${args[4]:-}" >"$MOCK_DS_STATUS_LABELS_STATE_FILE"
        fi
        exit 0
        ;;
    new-session)
        if [[ "${MOCK_TMUX_NEW_SESSION_FAIL:-0}" == "1" ]]; then
            # Lost-race simulation: record the -s name as created by a
            # concurrent creator so a later list-sessions adopts it.
            if [[ -n "${MOCK_TMUX_RACE_WINNER_FILE:-}" ]]; then
                for ((_i = 0; _i < ${#args[@]}; _i++)); do
                    if [[ "${args[_i]}" == "-s" ]]; then
                        printf '%s\n' "${args[_i + 1]:-}" \
                            >>"$MOCK_TMUX_RACE_WINNER_FILE"
                    fi
                done
            fi
            echo "mock tmux: new-session failed" >&2
            exit 1
        fi
        if [[ -n "${MOCK_TMUX_SERVER_FILE:-}" ]]; then
            : >"$MOCK_TMUX_SERVER_FILE"
        fi
        if [[ " ${args[*]} " == *" -P "* ]]; then
            printf '%s:%s\n' "$mock_identity_prefix" "${MOCK_TMUX_NEW_SESSION_ID:-\$1}"
        fi
        exit 0
        ;;
    if-shell|attach|switch-client|kill-session|rename-window|split-window|new-window|select-window|send-keys|set-window-option)
        exit 0
        ;;
esac
MOCK
chmod +x "$MOCK_BIN/tmux"

cat >"$MOCK_BIN/upterm" <<'MOCK'
#!/usr/bin/env bash
echo "upterm $*" >> "${TMUX_LOG:-/dev/null}"
if [[ "${MOCK_UPTERM_FAIL:-}" == 1 ]]; then
  exit 7
fi
if [[ "$1" == "host" ]]; then
  if [[ -n "${MOCK_UPTERM_PID_FILE:-}" ]]; then
    printf '%s\n' "$$" >"$MOCK_UPTERM_PID_FILE"
  fi
  if [[ "${MOCK_UPTERM_IGNORE_TERM:-}" == 1 ]]; then
    trap '[[ -z "${MOCK_UPTERM_TERM_FILE:-}" ]] || printf "term\n" >"$MOCK_UPTERM_TERM_FILE"' TERM
  fi
  known_hosts_file=""
  previous=""
  for arg; do
    if [[ "$previous" == "--known-hosts" ]]; then
      known_hosts_file="$arg"
      break
    fi
    previous="$arg"
  done
  if [[ -n "${MOCK_UPTERM_KNOWN_HOSTS_CAPTURE:-}" && -n "$known_hosts_file" ]]; then
    cat "$known_hosts_file" >"$MOCK_UPTERM_KNOWN_HOSTS_CAPTURE"
    printf 'upterm-known-hosts-path=%s\n' "$known_hosts_file" >>"${TMUX_LOG:-/dev/null}"
  fi
  # Execute the hosted command (bash -c "...") that writes the admin socket file.
  # Find args after "--" and run them so _share_start's admin socket polling works.
  found_dashdash=0
  hosted_args=()
  for arg; do
    if [[ "$found_dashdash" -eq 1 ]]; then
      hosted_args+=("$arg")
    elif [[ "$arg" == "--" ]]; then
      found_dashdash=1
    fi
  done
  if [[ ${#hosted_args[@]} -gt 0 ]]; then
    # Run hosted command in background (it sleeps forever, so we'll kill it on exit)
    export UPTERM_ADMIN_SOCKET="/tmp/mock-upterm-admin.sock"
    "${hosted_args[@]}" &
    hosted_pid=$!
    _mock_upterm_record_pid() {
      local recorded_pid="$1" weekday month day clock year extra temporary
      # Exercise a child exiting between the ps snapshot and identity capture.
      if [[ "$recorded_pid" != "$hosted_pid" &&
        -n "${MOCK_UPTERM_CHILD_RECORD_RACE_FILE:-}" &&
        ! -e "$MOCK_UPTERM_CHILD_RECORD_RACE_FILE" ]]; then
        : >"$MOCK_UPTERM_CHILD_RECORD_RACE_FILE"
        return 1
      fi
      if [[ -n "${DS_TEST_PID_LEDGER:-}" && -d "$DS_TEST_PID_LEDGER" &&
        ! -L "$DS_TEST_PID_LEDGER" ]]; then
        read -r weekday month day clock year extra \
          < <(LC_ALL=C ps -o lstart= -p "$recorded_pid")
        [[ -n "$weekday" && -n "$month" && -n "$day" &&
          -n "$clock" && -n "$year" && -z "${extra:-}" ]] || return 1
        temporary="$DS_TEST_PID_LEDGER/$recorded_pid.new.$$.$RANDOM"
        if ! (
          set -o noclobber
          printf '%s %s %s %s %s\n' \
            "$weekday" "$month" "$day" "$clock" "$year" \
            >"$temporary"
        ) 2>/dev/null || ! chmod 600 "$temporary" ||
          ! mv -f "$temporary" "$DS_TEST_PID_LEDGER/$recorded_pid"; then
          rm -f "$temporary"
          return 1
        fi
      fi
    }
    _mock_upterm_record_pid "$hosted_pid"
    hosted_child=""
    hosted_deadline=$((SECONDS + 10))
    while ((SECONDS < hosted_deadline)); do
      # Hosted setup runs short-lived commands before its persistent sleep.
      # A stale child snapshot is retryable; the deadline still fails closed.
      while read -r child parent; do
        [[ "$child" =~ ^[0-9]+$ && "$parent" == "$hosted_pid" ]] || continue
        if _mock_upterm_record_pid "$child"; then
          hosted_child="$child"
          break
        fi
      done < <(ps -axo pid=,ppid=)
      [[ -z "$hosted_child" ]] || break
      sleep 0.01
    done
    if [[ -z "$hosted_child" ]]; then
      kill -KILL "$hosted_pid" 2>/dev/null || true
      wait "$hosted_pid" 2>/dev/null || true
      exit 1
    fi
    if [[ -n "${MOCK_UPTERM_HOSTED_PID_FILE:-}" ]]; then
      printf '%s\n' "$hosted_pid" >"$MOCK_UPTERM_HOSTED_PID_FILE"
    fi
    _mock_upterm_cleanup_hosted() {
      local child parent
      local -a hosted_children=()
      while read -r child parent; do
        [[ "$child" =~ ^[0-9]+$ && "$parent" == "$hosted_pid" ]] || continue
        hosted_children+=("$child")
      done < <(ps -axo pid=,ppid=)
      kill -KILL "$hosted_pid" 2>/dev/null || true
      for child in "${hosted_children[@]+"${hosted_children[@]}"}"; do
        kill -KILL "$child" 2>/dev/null || true
      done
      wait "$hosted_pid" 2>/dev/null || true
    }
    trap _mock_upterm_cleanup_hosted EXIT
  fi
  # Write share info to stdout (goes to log file)
  printf '%s\n' "ssh session: ssh test@upterm.example"
  if [[ -n "${MOCK_UPTERM_EXIT_FILE:-}" ]]; then
    while [[ ! -e "$MOCK_UPTERM_EXIT_FILE" ]]; do
      sleep 0.01
    done
  else
    # Keep background process alive briefly if launched with & so kill -0 works.
    if [[ "${MOCK_UPTERM_IGNORE_TERM:-}" == 1 ]]; then
      mock_upterm_deadline=$((SECONDS + ${MOCK_UPTERM_SLEEP:-5}))
      while ((SECONDS < mock_upterm_deadline)); do
        sleep 1
      done
    else
      sleep "${MOCK_UPTERM_SLEEP:-5}"
    fi
  fi
  exit 0
fi
if [[ "$1" == "session" && "$2" == "current" ]]; then
  printf '%s\n' "ssh session: ssh test@upterm.example"
  exit 0
fi
exit 0
MOCK
chmod +x "$MOCK_BIN/upterm"

cat >"$MOCK_BIN/zsh" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
chmod +x "$MOCK_BIN/zsh"

export PATH="$MOCK_BIN:$PATH"
export TMUX_LOG

_reset_tmux_log() {
  : >"$TMUX_LOG"
}

_tmux_log() {
  cat "$TMUX_LOG" 2>/dev/null || true
}

# Reset globals before each lookup test
_reset_lookup() {
  # shellcheck disable=SC2034 # lookup_host reads the default method from CONNECT.
  CONNECT="ssh"
}
