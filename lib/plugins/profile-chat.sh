# shellcheck shell=bash
# ds profile: chat — single window running a chatbot (DS_CHAT_CHATBOT)
_profile_chat() {
  local session="${DS_PROFILE_TARGET:-$1}"
  local chatbot="${DS_CHAT_CHATBOT:-}"
  local dir="${DS_CHAT_DIR:-$HOME}"
  # %q-quote so a dir with spaces/quotes/specials produces a valid `cd`.
  _tmux_edit send-keys -t "$session:1" "cd $(printf '%q' "$dir")" C-m
  if [[ -n "$chatbot" ]]; then
    _tmux_edit rename-window -t "$session:1" "$chatbot"
    _tmux_edit send-keys -t "$session:1" "$chatbot" C-m
  fi
}
