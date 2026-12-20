# Native ZLE history search (/, ?, n, N, Ctrl+R) and history stepping wrappers.

_hx_after_history_nav() {
  emulate -L zsh
  _hx_mode=normal
  _hx_insert_mc=0
  _hx_ins_pos=()
  _hx_ins_kind=point
  _hx_ins_span=()
  _hx_ins_anc=()
  _hx_undo_clear
  _hx_reset_single $(( CURSOR > $#BUFFER ? $#BUFFER : CURSOR ))
  if zle 2>/dev/null; then
    zle -K hx-normal
  fi
  return 0
}

_hx_search_backward() {
  emulate -L zsh
  _hx_count=0
  _hx_clear_autosuggest
  {
    bindkey -M viins '^[' send-break
    zle .vi-history-search-backward
  } always {
    bindkey -M viins '^[' hx-exit-insert
    _hx_after_history_nav
  }
}

_hx_search_forward() {
  emulate -L zsh
  _hx_count=0
  _hx_clear_autosuggest
  {
    bindkey -M viins '^[' send-break
    zle .vi-history-search-forward
  } always {
    bindkey -M viins '^[' hx-exit-insert
    _hx_after_history_nav
  }
}

_hx_search_next() {
  emulate -L zsh
  _hx_count=0
  _hx_clear_autosuggest
  {
    zle .vi-repeat-search
  } always {
    _hx_after_history_nav
  }
}

_hx_search_prev() {
  emulate -L zsh
  _hx_count=0
  _hx_clear_autosuggest
  {
    zle .vi-rev-repeat-search
  } always {
    _hx_after_history_nav
  }
}

_hx_isearch_backward() {
  emulate -L zsh
  _hx_count=0
  _hx_clear_autosuggest
  {
    zle .history-incremental-search-backward
  } always {
    _hx_after_history_nav
  }
}

_hx_history_prev() {
  emulate -L zsh
  local -i count step
  _hx_take_count
  count=$REPLY
  _hx_clear_autosuggest
  for (( step = 0; step < count; step++ )); do
    zle .up-history || break
  done
  _hx_after_history_nav
}

_hx_history_next() {
  emulate -L zsh
  local -i count step
  _hx_take_count
  count=$REPLY
  _hx_clear_autosuggest
  for (( step = 0; step < count; step++ )); do
    zle .down-history || break
  done
  _hx_after_history_nav
}
