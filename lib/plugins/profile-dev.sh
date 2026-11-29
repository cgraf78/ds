# shellcheck shell=bash
# ds profile: dev — chatbot in top pane (if DS_DEV_CHATBOT set), login shell
# below, separate login shell window
_profile_dev() {
  local session="${DS_PROFILE_TARGET:-$1}"
  local chatbot="${DS_DEV_CHATBOT:-}"
  local dir="${DS_DEV_DIR:-$HOME}"
  local shell_name

  shell_name="$(_shell_name)"

  # %q-quote so a dir with spaces/quotes/specials produces a valid `cd`.
  _tmux_edit send-keys -t "$session:1" "cd $(printf '%q' "$dir")" C-m
  if [[ -n "$chatbot" ]]; then
    _tmux_edit rename-window -t "$session:1" "$chatbot"
    _tmux_edit send-keys -t "$session:1" "$chatbot" C-m
  fi
  _tmux_edit split-window -v -t "$session:1" -c "$dir" "$(_shell_login_cmd)"
  _tmux_edit new-window -t "$session" -n "$shell_name" -c "$dir" "$(_shell_login_cmd)"
  _tmux_edit select-window -t "$session:1"
}
