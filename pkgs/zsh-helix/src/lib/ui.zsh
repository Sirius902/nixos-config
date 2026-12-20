# ZLE highlight layering, cursor shapes, Pure/Ghostty/autosuggestions hooks, widgets, and keymaps.

typeset -gi _hx_as_saved=0
typeset -gi _hx_as_was_disabled=0

# Pause zsh-autosuggestions during multi-cursor Insert mode, then restore cleanly.
_hx_clear_autosuggest() {
  emulate -L zsh
  POSTDISPLAY=''
  if (( $+functions[_zsh_autosuggest_highlight_reset] )); then
    _zsh_autosuggest_highlight_reset
  fi
  return 0
}

_hx_autosuggest_sync() {
  emulate -L zsh
  if (( _hx_insert_mc )); then
    if (( ! _hx_as_saved )); then
      _hx_as_saved=1
      _hx_as_was_disabled=$(( ${+_ZSH_AUTOSUGGEST_DISABLED} ))
      typeset -g _ZSH_AUTOSUGGEST_DISABLED=1
    fi
    _hx_clear_autosuggest
  elif (( _hx_as_saved )); then
    _hx_as_saved=0
    if (( ! _hx_as_was_disabled )); then
      unset _ZSH_AUTOSUGGEST_DISABLED
    fi
  fi
}

# Resolve selection style dynamically: user override -> zle_highlight region -> ZLE standout.
_hx_resolve_selection_style() {
  emulate -L zsh
  if [[ -n ${ZSH_HELIX_STYLE_SELECTION:-} ]]; then
    REPLY=$ZSH_HELIX_STYLE_SELECTION
    return
  fi
  local entry=${zle_highlight[(r)region:*]-}
  if [[ -n $entry ]]; then
    entry=${entry#region:}
    if [[ -z $entry || $entry == none ]]; then
      REPLY=''
    else
      REPLY=$entry
    fi
  else
    REPLY='standout'
  fi
}

# Paint live preview matches on PREDISPLAY while inside s / S / K / Alt-K minibuffer.
_hx_paint_minibuffer_preview() {
  emulate -L zsh
  # Prevent zsh-syntax-highlighting from coloring the regex prompt as shell code.
  region_highlight=( "${(@)region_highlight:#*memo=zsh-syntax-highlighting*}" )
  region_highlight+=("${_hx_mb_base_hl[@]}")
  region_highlight+=("P${_hx_mb_prompt_start} ${_hx_mb_prompt_end} bold memo=zsh-helix")

  _hx_resolve_selection_style
  local sel_style=$REPLY
  local pri_sel_style=${ZSH_HELIX_STYLE_PRIMARY_SELECTION:-$sel_style}
  local sec_cur_style=${ZSH_HELIX_STYLE_SECONDARY_CURSOR:-standout,underline}

  local -i orig_len=$#_hx_mb_orig_buf p_off=$_hx_mb_p_off k n f t tc

  if [[ -z $BUFFER ]]; then
    # Empty pattern: keep the active selections visible on the original buffer.
    n=$#_hx_anc
    for (( k = 1; k <= n; k++ )); do
      f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
      t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
      tc=$(( t > orig_len ? orig_len : t ))
      if (( f < tc )); then
        if (( k == _hx_pri )); then
          [[ -n $pri_sel_style ]] && region_highlight+=("P$(( p_off + f )) $(( p_off + tc )) ${pri_sel_style} memo=zsh-helix")
        else
          [[ -n $sel_style ]] && region_highlight+=("P$(( p_off + f )) $(( p_off + tc )) ${sel_style} memo=zsh-helix")
        fi
      fi
    done
    return 0
  fi

  local -i matched=0
  case $_hx_mb_mode in
    select) _hx_compute_select_matches "$_hx_mb_orig_buf" "$BUFFER" && matched=1 ;;
    split)  _hx_compute_split_matches "$_hx_mb_orig_buf" "$BUFFER" && matched=1 ;;
    keep)   _hx_compute_filter_matches keep "$_hx_mb_orig_buf" "$BUFFER" && matched=1 ;;
    remove) _hx_compute_filter_matches remove "$_hx_mb_orig_buf" "$BUFFER" && matched=1 ;;
  esac

  (( matched )) || return 0

  local -i a h cur
  n=$#_hx_match_anc
  for (( k = 1; k <= n; k++ )); do
    a=${_hx_match_anc[$k]}
    h=${_hx_match_hed[$k]}
    f=$(( a < h ? a : h ))
    t=$(( a < h ? h : a ))
    tc=$(( t > orig_len ? orig_len : t ))
    (( f < tc )) || continue
    if (( k == _hx_match_pri )); then
      [[ -n $pri_sel_style ]] && region_highlight+=("P$(( p_off + f )) $(( p_off + tc )) ${pri_sel_style} memo=zsh-helix")
    else
      if (( tc - f > 1 )) && [[ -n $sel_style ]]; then
        region_highlight+=("P$(( p_off + f )) $(( p_off + tc )) ${sel_style} memo=zsh-helix")
      fi
      if [[ -n $sec_cur_style ]]; then
        cur=$(( a > h ? f : tc - 1 ))
        region_highlight+=("P$(( p_off + cur )) $(( p_off + cur + 1 )) ${sec_cur_style} memo=zsh-helix")
      fi
    fi
  done
  return 0
}

# Repaint memo=zsh-helix selection and secondary-cursor spans in region_highlight.
_hx_sync_highlights() {
  emulate -L zsh
  region_highlight=( "${(@)region_highlight:#*memo=zsh-helix}" )

  local -i len=$#BUFFER k n
  local sec_cur_style=${ZSH_HELIX_STYLE_SECONDARY_CURSOR:-standout,underline}

  # Multi-cursor Insert mode: highlight secondary insertion cursors.
  if [[ $_hx_mode == insert ]]; then
    if (( _hx_insert_mc )); then
      n=$#_hx_ins_pos
      local -i p
      for (( k = 1; k <= n; k++ )); do
        (( k == _hx_pri )) && continue
        p=${_hx_ins_pos[$k]}
        if (( p < len )); then
          region_highlight+=("$p $(( p + 1 )) ${sec_cur_style} memo=zsh-helix")
        fi
      done
    fi
    return 0
  fi

  _hx_resolve_selection_style
  local sel_style=$REPLY
  local pri_sel_style=${ZSH_HELIX_STYLE_PRIMARY_SELECTION:-$sel_style}

  n=$#_hx_anc
  local -i a h f t tc cur
  for (( k = 1; k <= n; k++ )); do
    a=${_hx_anc[$k]}
    h=${_hx_hed[$k]}
    f=$(( a < h ? a : h ))
    t=$(( a < h ? h : a ))
    tc=$(( t > len ? len : t ))

    if (( k == _hx_pri )); then
      if (( t - f > 1 && f < tc )) && [[ -n $pri_sel_style ]]; then
        region_highlight+=("$f $tc ${pri_sel_style} memo=zsh-helix")
      fi
    else
      if (( t - f > 1 && f < tc )) && [[ -n $sel_style ]]; then
        region_highlight+=("$f $tc ${sel_style} memo=zsh-helix")
      fi
      _hx_cursor_of $a $h
      cur=$REPLY
      if (( cur < len )) && [[ -n $sec_cur_style ]]; then
        region_highlight+=("$cur $(( cur + 1 )) ${sec_cur_style} memo=zsh-helix")
      fi
    fi
  done

  return 0
}

# Single-pass zle-line-pre-redraw hook: tracks single-cursor Insert moves and paints highlights.
_hx_zle_line_pre_redraw() {
  emulate -L zsh
  if (( ZLE_RECURSIVE )); then
    region_highlight=( "${(@)region_highlight:#*memo=zsh-helix}" )
    [[ -n $_hx_mb_mode ]] && _hx_paint_minibuffer_preview
    return 0
  fi

  # Track cursor moves and forward deletes in viins without wrapping ZLE builtins.
  if [[ $_hx_mode == insert ]] && (( ! _hx_insert_mc )); then
    if [[ $_hx_ins_kind != point ]]; then
      local -i dlen=$(( $#BUFFER - _hx_ins_prev_len ))
      local -i dcur=$(( CURSOR - _hx_ins_prev_cur ))
      if (( dlen == 0 && dcur != 0 )); then
        _hx_ins_kind=point
      elif [[ $_hx_ins_kind == after ]] && (( CURSOR <= _hx_ins_orig_f )); then
        _hx_ins_kind=point
      elif [[ $_hx_ins_kind == before || $_hx_ins_kind == after ]] && (( dlen < 0 && dcur == 0 )); then
        local -i del_n=$(( -dlen ))
        if (( del_n <= $#_hx_ins_orig_right )); then
          local new_right=${_hx_ins_orig_right[$(( del_n + 1 )),-1]}
          if [[ ${BUFFER[$(( CURSOR + 1 )),-1]} == $new_right ]]; then
            _hx_ins_orig_right=$new_right
            if [[ $_hx_ins_kind == before ]]; then
              (( _hx_ins_orig_span -= del_n ))
              (( _hx_ins_orig_span < 1 )) && _hx_ins_kind=point
            fi
          else
            _hx_ins_kind=point
          fi
        else
          _hx_ins_kind=point
        fi
      fi
    fi
    _hx_ins_prev_len=$#BUFFER
    _hx_ins_prev_cur=$CURSOR
  fi

  _hx_sync_highlights
  return 0
}

# Emit DECSCUSR cursor shape matching Insert (bar), Normal (block), Select (underline).
_hx_apply_cursor_shape() {
  emulate -L zsh
  [[ -t 1 ]] || return 0
  local -i force=${1:-0}
  local -i steady=0
  [[ ${GHOSTTY_SHELL_FEATURES:-} == *cursor:steady* ]] && steady=1

  local ins_code=${ZSH_HELIX_CURSOR_INSERT:-$(( 5 + steady ))}
  local norm_code=${ZSH_HELIX_CURSOR_NORMAL:-$(( 1 + steady ))}
  local sel_code=${ZSH_HELIX_CURSOR_SELECT:-$(( 3 + steady ))}

  local code
  case ${KEYMAP:-main} in
    hx-select)
      code=$sel_code
      ;;
    hx-normal|hx-goto|hx-match|hx-match-in|hx-match-around|hx-space|vicmd|visual)
      code=$norm_code
      ;;
    *)
      code=$ins_code
      ;;
  esac

  local seq=$'\e['"${code} q"
  if (( force )) || [[ $seq != $_hx_last_cursor_seq ]]; then
    print -rn -- "$seq"
    _hx_last_cursor_seq=$seq
  fi
}

# Update Pure prompt glyph (❯ / ❮) cleanly without touching Pure's exit-code colors.
_hx_update_pure_prompt() {
  emulate -L zsh
  (( ${+prompt_pure_state} )) || return 0
  [[ ${CONTEXT:-start} == cont ]] && return 0

  local mode_kind sym
  case ${KEYMAP:-main} in
    hx-normal|hx-select|hx-goto|hx-match|hx-match-in|hx-match-around|hx-space|vicmd|visual)
      mode_kind=cmd
      sym=${PURE_PROMPT_VICMD_SYMBOL:-❮}
      ;;
    *)
      mode_kind=ins
      sym=${PURE_PROMPT_SYMBOL:-❯}
      ;;
  esac

  if [[ $mode_kind != $_hx_last_pure_mode ]]; then
    _hx_last_pure_mode=$mode_kind
    prompt_pure_state[prompt]=${sym//\%/%%}
    zle && zle .reset-prompt
  fi
}

_hx_zle_keymap_select() {
  emulate -L zsh
  _hx_autosuggest_sync
  _hx_update_pure_prompt
  # Force emit because Ghostty's hook may have just written a bar cursor for custom keymaps.
  _hx_apply_cursor_shape 1
  return 0
}

_hx_zle_line_init() {
  emulate -L zsh
  _hx_insert_mc=0
  _hx_ins_pos=()
  _hx_ins_kind=point
  _hx_ins_span=()
  _hx_ins_anc=()
  _hx_ins_orig_left=''
  _hx_ins_orig_right=''
  _hx_autosuggest_sync
  _hx_undo_clear
  _hx_count=0
  _hx_sticky_cols=()
  _hx_last_pure_mode=''
  _hx_last_cursor_seq=''

  if [[ $ZSH_HELIX_START_MODE == normal ]]; then
    _hx_mode=normal
    _hx_reset_single $CURSOR
    zle -K hx-normal
  else
    _hx_mode=insert
    _hx_anc=(0)
    _hx_hed=(1)
    _hx_pri=1
    _hx_ins_prev_len=$#BUFFER
    _hx_ins_prev_cur=$CURSOR
    _hx_undo_begin
    zle -K viins
  fi

  _hx_update_pure_prompt
  _hx_apply_cursor_shape 1
  return 0
}

_hx_zle_line_finish() {
  emulate -L zsh
  _hx_insert_mc=0
  _hx_ins_pos=()
  _hx_ins_kind=point
  _hx_ins_span=()
  _hx_ins_anc=()
  _hx_tx_active=0
  _hx_autosuggest_sync
  region_highlight=( "${(@)region_highlight:#*memo=zsh-helix}" )
  _hx_last_pure_mode=''
  return 0
}

_hx_preexec() {
  emulate -L zsh
  [[ -t 1 ]] && print -rn -- $'\e[0 q'
  _hx_last_cursor_seq=''
}

# Re-anchor our ZLE hooks to the end of add-zle-hook-widget after Ghostty's deferred init
# and zsh-syntax-highlighting have both registered theirs.
_hx_precmd_anchor() {
  emulate -L zsh
  # Wait if Ghostty's deferred init is still queued in precmd_functions.
  if (( ${precmd_functions[(Ie)_ghostty_deferred_init]} )); then
    precmd_functions=( ${precmd_functions:#_hx_precmd_anchor} _hx_precmd_anchor )
    return 0
  fi

  if (( $+functions[add-zle-hook-widget] )); then
    local hook fn
    for hook fn in \
      zle-line-pre-redraw _hx_zle_line_pre_redraw \
      zle-keymap-select   _hx_zle_keymap_select \
      zle-line-init       _hx_zle_line_init \
      zle-line-finish     _hx_zle_line_finish
    do
      add-zle-hook-widget -d $hook $fn 2>/dev/null || true
      add-zle-hook-widget $hook $fn
    done
  fi

  _hx_hooks_anchored=1
  precmd_functions=( ${precmd_functions:#_hx_precmd_anchor} )
}

# Widget wrappers.

# Count accumulation.
_hx_w_count_digit() {
  emulate -L zsh
  local -i d=$KEYS
  _hx_count=$(( _hx_count * 10 + d ))
  (( _hx_count > 99999 )) && _hx_count=99999
  return 0
}

_hx_w_count_zero() {
  emulate -L zsh
  if (( _hx_count > 0 )); then
    _hx_count=$(( _hx_count * 10 ))
    (( _hx_count > 99999 )) && _hx_count=99999
  fi
  return 0
}

# Exit Select mode back to Normal mode (always returns 0 so ZLE never rings ^G).
_hx_exit_select_if_active() {
  emulate -L zsh
  if [[ $_hx_mode == select ]]; then
    _hx_mode=normal
    if zle 2>/dev/null; then
      zle -K hx-normal
    fi
  fi
  return 0
}

# Mode transitions.
_hx_w_enter_normal() {
  emulate -L zsh
  _hx_count=0
  _hx_mode=normal
  _hx_normalize
  zle -K hx-normal
}

_hx_w_toggle_select() {
  emulate -L zsh
  _hx_count=0
  if [[ $_hx_mode == select ]]; then
    _hx_mode=normal
    zle -K hx-normal
  else
    _hx_mode=select
    _hx_clear_autosuggest
    zle -K hx-select
  fi
}

_hx_w_exit_insert() {
  emulate -L zsh
  _hx_exit_insert
  _hx_autosuggest_sync
}

# Prefix sub-keymap entry & cancel.
_hx_w_prefix_goto()   { emulate -L zsh; _hx_prefix_return=$KEYMAP; zle -K hx-goto; }
_hx_w_prefix_match()  { emulate -L zsh; _hx_prefix_return=$KEYMAP; zle -K hx-match; }
_hx_w_prefix_space()  { emulate -L zsh; _hx_prefix_return=$KEYMAP; zle -K hx-space; }
_hx_w_prefix_min()    { emulate -L zsh; zle -K hx-match-in; }
_hx_w_prefix_maround(){ emulate -L zsh; zle -K hx-match-around; }
_hx_w_prefix_cancel() { emulate -L zsh; _hx_count=0; zle -K $_hx_prefix_return; }

_hx_finish_prefix() {
  emulate -L zsh
  zle -K $_hx_prefix_return
}

# Read a single literal character for f/t/F/T/r/ms/md/mr; returns 1 on Esc/Ctrl-C.
_hx_read_char() {
  emulate -L zsh
  local ch=''
  read -k 1 -r ch || return 1
  [[ $ch == $'\e' || $ch == $'\C-c' || $ch == $'\C-g' ]] && return 1
  [[ $ch == $'\r' ]] && ch=$'\n'
  REPLY=$ch
  return 0
}

# Normal / Select motion widgets (zero forks on hot path).
_hx_w_left()          { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_left $e; }
_hx_w_right()         { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_right $e; }
_hx_w_down()          { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_vertical 1 $e 1; }
_hx_w_up()            { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_vertical -1 $e 1; }
_hx_w_word_next()     { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_word_next_start 0 $e; }
_hx_w_WORD_next()     { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_word_next_start 1 $e; }
_hx_w_word_end()      { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_word_next_end 0 $e; }
_hx_w_WORD_end()      { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_word_next_end 1 $e; }
_hx_w_word_prev()     { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_word_prev_start 0 $e; }
_hx_w_WORD_prev()     { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_word_prev_start 1 $e; }
_hx_w_find_next()     { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_read_char && _hx_motion_find_char f "$REPLY" $e; return 0; }
_hx_w_till_next()     { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_read_char && _hx_motion_find_char t "$REPLY" $e; return 0; }
_hx_w_find_prev()     { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_read_char && _hx_motion_find_char F "$REPLY" $e; return 0; }
_hx_w_till_prev()     { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_read_char && _hx_motion_find_char T "$REPLY" $e; return 0; }
_hx_w_repeat_find()   { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_repeat_find $e; return 0; }
_hx_w_extend_line()   { emulate -L zsh; _hx_motion_extend_line; }
_hx_w_line_bounds()   { emulate -L zsh; _hx_motion_extend_to_line_bounds; }
_hx_w_shrink_bounds() { emulate -L zsh; _hx_motion_shrink_to_line_bounds; }
_hx_w_trim_sels()     { emulate -L zsh; _hx_trim_selections; }
_hx_w_select_all()    { emulate -L zsh; _hx_motion_select_all; }
_hx_w_collapse()      { emulate -L zsh; _hx_collapse_selection; }
_hx_w_flip()          { emulate -L zsh; _hx_flip_selections; }
_hx_w_forward()       { emulate -L zsh; _hx_ensure_forward; }

# Goto widgets.
_hx_w_line_start()    { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_goto_line_start $e; }
_hx_w_line_end()      { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_goto_line_end $e; }
_hx_w_goto_line()     { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_goto_line $e; }
_hx_w_goto_start()    { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_goto_line_start $e; _hx_finish_prefix; }
_hx_w_goto_end()      { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_goto_line_end $e; _hx_finish_prefix; }
_hx_w_goto_nonblank() { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_goto_first_nonblank $e; _hx_finish_prefix; }
_hx_w_goto_first()    { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_goto_first_line $e; _hx_finish_prefix; }
_hx_w_goto_last()     { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_goto_last_line $e; _hx_finish_prefix; }
_hx_w_goto_down()     { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_vertical 1 $e 0; _hx_finish_prefix; }
_hx_w_goto_up()       { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_motion_vertical -1 $e 0; _hx_finish_prefix; }
_hx_w_goto_word() {
  emulate -L zsh
  local -i e=0
  [[ $_hx_mode == select ]] && e=1
  _hx_goto_word $e
  [[ $KEYMAP == hx-goto ]] && _hx_finish_prefix
  return 0
}

# Match / textobject / surround widgets.
_hx_w_match_bracket()  { emulate -L zsh; local -i e=0; [[ $_hx_mode == select ]] && e=1; _hx_match_bracket $e; _hx_finish_prefix; }
_hx_w_textobj_inner()  { emulate -L zsh; _hx_select_textobject inner "$KEYS"; _hx_finish_prefix; }
_hx_w_textobj_around() { emulate -L zsh; _hx_select_textobject around "$KEYS"; _hx_finish_prefix; }
_hx_w_surround_add() {
  emulate -L zsh
  if _hx_read_char; then
    _hx_surround_add "$REPLY"
    _hx_mode=normal
    zle 2>/dev/null && zle -K hx-normal
  else
    _hx_finish_prefix
  fi
  return 0
}
_hx_w_surround_del() {
  emulate -L zsh
  if _hx_read_char && _hx_surround_delete "$REPLY"; then
    _hx_mode=normal
    zle 2>/dev/null && zle -K hx-normal
  else
    _hx_finish_prefix
  fi
  return 0
}
_hx_w_surround_rep() {
  emulate -L zsh
  local from_ch to_ch
  if _hx_read_char; then
    from_ch=$REPLY
    if _hx_read_char && _hx_surround_replace "$from_ch" "$REPLY"; then
      _hx_mode=normal
      zle 2>/dev/null && zle -K hx-normal
      return 0
    fi
  fi
  _hx_finish_prefix
  return 0
}

# Editing widgets.
_hx_w_insert()           { emulate -L zsh; _hx_insert_before; _hx_autosuggest_sync; return 0; }
_hx_w_append()           { emulate -L zsh; _hx_append_after; _hx_autosuggest_sync; return 0; }
_hx_w_insert_bol()       { emulate -L zsh; _hx_insert_line_start; _hx_autosuggest_sync; return 0; }
_hx_w_append_eol()       { emulate -L zsh; _hx_append_line_end; _hx_autosuggest_sync; return 0; }
_hx_w_open_below()       { emulate -L zsh; _hx_open_line below; _hx_autosuggest_sync; return 0; }
_hx_w_open_above()       { emulate -L zsh; _hx_open_line above; _hx_autosuggest_sync; return 0; }
_hx_w_delete()           { emulate -L zsh; _hx_delete_selections 1 0; }
_hx_w_delete_noyank()    { emulate -L zsh; _hx_delete_selections 0 0; }
_hx_w_change()           { emulate -L zsh; _hx_delete_selections 1 1; _hx_autosuggest_sync; return 0; }
_hx_w_change_noyank()    { emulate -L zsh; _hx_delete_selections 0 1; _hx_autosuggest_sync; return 0; }
_hx_w_yank()             { emulate -L zsh; _hx_yank_selections 0 0; _hx_exit_select_if_active; }
_hx_w_yank_joined()      { emulate -L zsh; _hx_yank_selections 1 0; _hx_exit_select_if_active; }
_hx_w_paste_after()      { emulate -L zsh; _hx_paste_selections after 0; _hx_exit_select_if_active; }
_hx_w_paste_before()     { emulate -L zsh; _hx_paste_selections before 0; _hx_exit_select_if_active; }
_hx_w_replace_yank()     { emulate -L zsh; _hx_paste_selections replace 0; _hx_exit_select_if_active; }
_hx_w_replace_char()     { emulate -L zsh; if _hx_read_char; then _hx_replace_chars "$REPLY"; _hx_exit_select_if_active; fi; return 0; }
_hx_w_switch_case()      { emulate -L zsh; _hx_transform_case switch; _hx_exit_select_if_active; }
_hx_w_lower_case()       { emulate -L zsh; _hx_transform_case lower; _hx_exit_select_if_active; }
_hx_w_upper_case()       { emulate -L zsh; _hx_transform_case upper; _hx_exit_select_if_active; }
_hx_w_join_lines()       { emulate -L zsh; _hx_join_lines 0; }
_hx_w_join_lines_space() { emulate -L zsh; _hx_join_lines 1; }
_hx_w_indent()           { emulate -L zsh; _hx_indent_lines indent; _hx_exit_select_if_active; }
_hx_w_unindent()         { emulate -L zsh; _hx_indent_lines unindent; _hx_exit_select_if_active; }
_hx_w_undo()             { emulate -L zsh; _hx_undo; }
_hx_w_redo()             { emulate -L zsh; _hx_redo; }
_hx_w_bracketed_paste()  { emulate -L zsh; _hx_bracketed_paste; }
_hx_w_edit_command_line() {
  emulate -L zsh
  _hx_undo_begin
  {
    zle edit-command-line
    if [[ $BUFFER != $_hx_tx_buf ]]; then
      _hx_mode=normal
      _hx_reset_single $CURSOR
      zle 2>/dev/null && zle -K hx-normal
    fi
  } always {
    _hx_undo_commit
  }
  return 0
}

# Space (clipboard) widgets.
_hx_w_clip_yank()        { emulate -L zsh; _hx_yank_selections 0 1; _hx_mode=normal; zle 2>/dev/null && zle -K hx-normal; return 0; }
_hx_w_clip_yank_main()   { emulate -L zsh; _hx_yank_main_clipboard; _hx_mode=normal; zle 2>/dev/null && zle -K hx-normal; return 0; }
_hx_w_clip_yank_joined() { emulate -L zsh; _hx_yank_selections 1 1; _hx_mode=normal; zle 2>/dev/null && zle -K hx-normal; return 0; }
_hx_w_clip_paste_after() { emulate -L zsh; _hx_paste_selections after 1; _hx_mode=normal; zle 2>/dev/null && zle -K hx-normal; return 0; }
_hx_w_clip_paste_before(){ emulate -L zsh; _hx_paste_selections before 1; _hx_mode=normal; zle 2>/dev/null && zle -K hx-normal; return 0; }
_hx_w_clip_replace()     { emulate -L zsh; _hx_paste_selections replace 1; _hx_mode=normal; zle 2>/dev/null && zle -K hx-normal; return 0; }

_hx_w_noop() { emulate -L zsh; return 0; }

# Wrap viins history navigation so recalling a history line resets undo history cleanly.
_hx_viins_history_wrap() {
  emulate -L zsh
  local builtin_w=$1
  local -i old_hist=${HISTNO:-0}
  zle "$builtin_w"
  _hx_ins_kind=point
  if (( ${HISTNO:-0} != old_hist )); then
    _hx_undo_clear
    _hx_undo_begin
    _hx_ins_prev_len=$#BUFFER
    _hx_ins_prev_cur=$CURSOR
  fi
  return 0
}
_hx_w_viins_up()      { emulate -L zsh; _hx_viins_history_wrap .up-line-or-history; }
_hx_w_viins_down()    { emulate -L zsh; _hx_viins_history_wrap .down-line-or-history; }
_hx_w_viins_isearch() { emulate -L zsh; _hx_viins_history_wrap .history-incremental-search-backward; }

# Multi-cursor widgets.
_hx_w_copy_below()     { emulate -L zsh; _hx_copy_selection_line 1; }
_hx_w_copy_above()     { emulate -L zsh; _hx_copy_selection_line -1; }
_hx_w_select_regex()   { emulate -L zsh; _hx_select_regex_prompt; }
_hx_w_split_regex()    { emulate -L zsh; _hx_split_regex_prompt; }
_hx_w_keep_regex()     { emulate -L zsh; _hx_keep_regex_prompt; }
_hx_w_remove_regex()   { emulate -L zsh; _hx_remove_regex_prompt; }
_hx_w_split_newlines() { emulate -L zsh; _hx_split_on_newlines; }
_hx_w_merge_sels()     { emulate -L zsh; _hx_merge_selections; }
_hx_w_keep_primary()   { emulate -L zsh; _hx_keep_primary; }
_hx_w_remove_primary() { emulate -L zsh; _hx_remove_primary; }
_hx_w_rot_pri_prev()   { emulate -L zsh; _hx_rotate_primary -1; }
_hx_w_rot_pri_next()   { emulate -L zsh; _hx_rotate_primary 1; }
_hx_w_rot_cnt_prev()   { emulate -L zsh; _hx_rotate_contents -1; }
_hx_w_rot_cnt_next()   { emulate -L zsh; _hx_rotate_contents 1; }

# Register widgets, build keymaps, configure zsh-autosuggestions, and install hooks.
_hx_init() {
  emulate -L zsh

  # Keep Escape responsive without splitting Alt/arrow escape sequences over SSH.
  if (( ${KEYTIMEOUT:-40} == 40 )); then
    KEYTIMEOUT=5
  fi

  local -A widget_map=(
    hx-count-digit      _hx_w_count_digit
    hx-count-zero       _hx_w_count_zero
    hx-enter-normal     _hx_w_enter_normal
    hx-toggle-select    _hx_w_toggle_select
    hx-exit-insert      _hx_w_exit_insert
    hx-prefix-goto      _hx_w_prefix_goto
    hx-prefix-match     _hx_w_prefix_match
    hx-prefix-space     _hx_w_prefix_space
    hx-prefix-min       _hx_w_prefix_min
    hx-prefix-maround   _hx_w_prefix_maround
    hx-prefix-cancel    _hx_w_prefix_cancel
    hx-left             _hx_w_left
    hx-right            _hx_w_right
    hx-down             _hx_w_down
    hx-up               _hx_w_up
    hx-word-next        _hx_w_word_next
    hx-WORD-next        _hx_w_WORD_next
    hx-word-end         _hx_w_word_end
    hx-WORD-end         _hx_w_WORD_end
    hx-word-prev        _hx_w_word_prev
    hx-WORD-prev        _hx_w_WORD_prev
    hx-find-next        _hx_w_find_next
    hx-till-next        _hx_w_till_next
    hx-find-prev        _hx_w_find_prev
    hx-till-prev        _hx_w_till_prev
    hx-repeat-find      _hx_w_repeat_find
    hx-extend-line      _hx_w_extend_line
    hx-line-bounds      _hx_w_line_bounds
    hx-shrink-line-bounds _hx_w_shrink_bounds
    hx-trim-selections  _hx_w_trim_sels
    hx-select-all       _hx_w_select_all
    hx-collapse         _hx_w_collapse
    hx-flip             _hx_w_flip
    hx-forward          _hx_w_forward
    hx-line-start       _hx_w_line_start
    hx-line-end         _hx_w_line_end
    hx-goto-line        _hx_w_goto_line
    hx-goto-start       _hx_w_goto_start
    hx-goto-end         _hx_w_goto_end
    hx-goto-nonblank    _hx_w_goto_nonblank
    hx-goto-first       _hx_w_goto_first
    hx-goto-last        _hx_w_goto_last
    hx-goto-down        _hx_w_goto_down
    hx-goto-up          _hx_w_goto_up
    hx-goto-word        _hx_w_goto_word
    hx-match-bracket    _hx_w_match_bracket
    hx-textobj-inner    _hx_w_textobj_inner
    hx-textobj-around   _hx_w_textobj_around
    hx-surround-add     _hx_w_surround_add
    hx-surround-del     _hx_w_surround_del
    hx-surround-rep     _hx_w_surround_rep
    hx-insert           _hx_w_insert
    hx-append           _hx_w_append
    hx-insert-bol       _hx_w_insert_bol
    hx-append-eol       _hx_w_append_eol
    hx-open-below       _hx_w_open_below
    hx-open-above       _hx_w_open_above
    hx-delete           _hx_w_delete
    hx-delete-noyank    _hx_w_delete_noyank
    hx-change           _hx_w_change
    hx-change-noyank    _hx_w_change_noyank
    hx-yank             _hx_w_yank
    hx-yank-joined      _hx_w_yank_joined
    hx-paste-after      _hx_w_paste_after
    hx-paste-before     _hx_w_paste_before
    hx-replace-yank     _hx_w_replace_yank
    hx-replace-char     _hx_w_replace_char
    hx-switch-case      _hx_w_switch_case
    hx-lower-case       _hx_w_lower_case
    hx-upper-case       _hx_w_upper_case
    hx-join-lines       _hx_w_join_lines
    hx-join-lines-space _hx_w_join_lines_space
    hx-indent           _hx_w_indent
    hx-unindent         _hx_w_unindent
    hx-undo             _hx_w_undo
    hx-redo             _hx_w_redo
    hx-bracketed-paste  _hx_w_bracketed_paste
    hx-edit-command-line _hx_w_edit_command_line
    hx-clip-yank        _hx_w_clip_yank
    hx-clip-yank-main   _hx_w_clip_yank_main
    hx-clip-yank-joined _hx_w_clip_yank_joined
    hx-clip-paste-after _hx_w_clip_paste_after
    hx-clip-paste-before _hx_w_clip_paste_before
    hx-clip-replace     _hx_w_clip_replace
    hx-noop             _hx_w_noop
    hx-copy-below       _hx_w_copy_below
    hx-copy-above       _hx_w_copy_above
    hx-select-regex     _hx_w_select_regex
    hx-split-regex      _hx_w_split_regex
    hx-keep-regex       _hx_w_keep_regex
    hx-remove-regex     _hx_w_remove_regex
    hx-split-newlines   _hx_w_split_newlines
    hx-merge-selections _hx_w_merge_sels
    hx-keep-primary     _hx_w_keep_primary
    hx-remove-primary   _hx_w_remove_primary
    hx-rot-pri-prev     _hx_w_rot_pri_prev
    hx-rot-pri-next     _hx_w_rot_pri_next
    hx-rot-cnt-prev     _hx_w_rot_cnt_prev
    hx-rot-cnt-next     _hx_w_rot_cnt_next
    hx-search-backward  _hx_search_backward
    hx-search-forward   _hx_search_forward
    hx-search-next      _hx_search_next
    hx-search-prev      _hx_search_prev
    hx-isearch-backward _hx_isearch_backward
    hx-history-prev     _hx_history_prev
    hx-history-next     _hx_history_next
    hx-mc-self-insert     _hx_mc_self_insert
    hx-mc-insert-tab      _hx_mc_insert_tab
    hx-mc-backward-delete _hx_mc_backward_delete
    hx-mc-delete-char     _hx_mc_delete_char
    hx-mc-insert-newline  _hx_mc_insert_newline
    hx-mc-bkill-word      _hx_mc_backward_kill_word
    hx-mc-kill-bol        _hx_mc_kill_to_bol
    hx-mc-kill-eol        _hx_mc_kill_to_eol
    hx-mc-left            _hx_mc_move_left
    hx-mc-right           _hx_mc_move_right
    hx-mc-up              _hx_mc_move_up
    hx-mc-down            _hx_mc_move_down
    hx-mc-word-left       _hx_mc_move_word_left
    hx-mc-word-right      _hx_mc_move_word_right
    hx-mc-bol             _hx_mc_line_start
    hx-mc-eol             _hx_mc_line_end
    hx-viins-up           _hx_w_viins_up
    hx-viins-down         _hx_w_viins_down
    hx-viins-isearch      _hx_w_viins_isearch
  )

  local w fn
  for w fn in ${(kv)widget_map}; do
    zle -N $w $fn
  done

  # Link main -> viins so Insert mode inherits standard shell editing and completion.
  bindkey -v

  # Insert mode (viins): keep native C self-insert/backspace for vi-history-search and autosuggestions.
  bindkey -M viins '^['      hx-exit-insert
  bindkey -M viins '^?'      backward-delete-char
  bindkey -M viins '^H'      backward-delete-char
  bindkey -M viins '^[[3~'       delete-char
  bindkey -M viins '^[^M'        hx-mc-insert-newline
  bindkey -M viins '^[[13;2u'    hx-mc-insert-newline
  bindkey -M viins '^[[27;2;13~' hx-mc-insert-newline
  bindkey -M viins '^[[13;3u'    hx-mc-insert-newline
  bindkey -M viins '^[[27;3;13~' hx-mc-insert-newline
  bindkey -M viins '^[[13;5u'    hx-mc-insert-newline
  bindkey -M viins '^[[27;5;13~' hx-mc-insert-newline
  bindkey -M viins '^[[A'    hx-viins-up
  bindkey -M viins '^[OA'    hx-viins-up
  bindkey -M viins '^[[B'    hx-viins-down
  bindkey -M viins '^[OB'    hx-viins-down
  bindkey -M viins '^[[C'    forward-char
  bindkey -M viins '^[OC'    forward-char
  bindkey -M viins '^[[D'    backward-char
  bindkey -M viins '^[OD'    backward-char
  bindkey -M viins '^[[H'    beginning-of-line
  bindkey -M viins '^[OH'    beginning-of-line
  bindkey -M viins '^[[F'    end-of-line
  bindkey -M viins '^[OF'    end-of-line
  bindkey -M viins '^E'      end-of-line
  bindkey -M viins '^A'      beginning-of-line
  bindkey -M viins '^[[1;3C' forward-word
  bindkey -M viins '^[f'     forward-word
  bindkey -M viins '^[[1;3D' backward-word
  bindkey -M viins '^[b'     backward-word
  bindkey -M viins '^R'      hx-viins-isearch
  (( $+widgets[edit-command-line] )) && bindkey -M viins '^X^E' edit-command-line

  local km
  for km in hx-normal hx-select hx-insert-mc hx-goto hx-match hx-match-in hx-match-around hx-space hx-minibuffer; do
    bindkey -D $km 2>/dev/null || true
    bindkey -N $km
  done

  # Multi-cursor Insert keymap (active only when multiple cursors are editing simultaneously).
  bindkey -M hx-insert-mc '^['      hx-exit-insert
  bindkey -M hx-insert-mc -R ' '-'~' hx-mc-self-insert
  bindkey -M hx-insert-mc -R '\M-^@'-'\M-^?' hx-mc-self-insert
  bindkey -M hx-insert-mc '^I'      hx-mc-insert-tab
  bindkey -M hx-insert-mc '^?'      hx-mc-backward-delete
  bindkey -M hx-insert-mc '^H'      hx-mc-backward-delete
  bindkey -M hx-insert-mc '^[[3~'   hx-mc-delete-char
  bindkey -M hx-insert-mc '^D'      hx-mc-delete-char
  bindkey -M hx-insert-mc '^W'      hx-mc-bkill-word
  bindkey -M hx-insert-mc '^U'      hx-mc-kill-bol
  bindkey -M hx-insert-mc '^K'      hx-mc-kill-eol
  bindkey -M hx-insert-mc '^[[D'    hx-mc-left
  bindkey -M hx-insert-mc '^[OD'    hx-mc-left
  bindkey -M hx-insert-mc '^[[C'    hx-mc-right
  bindkey -M hx-insert-mc '^[OC'    hx-mc-right
  bindkey -M hx-insert-mc '^[[A'    hx-mc-up
  bindkey -M hx-insert-mc '^[OA'    hx-mc-up
  bindkey -M hx-insert-mc '^[[B'    hx-mc-down
  bindkey -M hx-insert-mc '^[OB'    hx-mc-down
  bindkey -M hx-insert-mc '^[b'     hx-mc-word-left
  bindkey -M hx-insert-mc '^[[1;3D' hx-mc-word-left
  bindkey -M hx-insert-mc '^[f'     hx-mc-word-right
  bindkey -M hx-insert-mc '^[[1;3C' hx-mc-word-right
  bindkey -M hx-insert-mc '^[[H'    hx-mc-bol
  bindkey -M hx-insert-mc '^[OH'    hx-mc-bol
  bindkey -M hx-insert-mc '^[[1~'   hx-mc-bol
  bindkey -M hx-insert-mc '^A'      hx-mc-bol
  bindkey -M hx-insert-mc '^[[F'    hx-mc-eol
  bindkey -M hx-insert-mc '^[OF'    hx-mc-eol
  bindkey -M hx-insert-mc '^[[4~'   hx-mc-eol
  bindkey -M hx-insert-mc '^E'      hx-mc-eol
  bindkey -M hx-insert-mc '^[[2~'   hx-noop
  bindkey -M hx-insert-mc '^[[5~'   hx-noop
  bindkey -M hx-insert-mc '^[[6~'   hx-noop
  bindkey -M hx-insert-mc '^[[200~' hx-bracketed-paste
  bindkey -M hx-insert-mc '^[^M'        hx-mc-insert-newline
  bindkey -M hx-insert-mc '^[[13;2u'    hx-mc-insert-newline
  bindkey -M hx-insert-mc '^[[27;2;13~' hx-mc-insert-newline
  bindkey -M hx-insert-mc '^[[13;3u'    hx-mc-insert-newline
  bindkey -M hx-insert-mc '^[[27;3;13~' hx-mc-insert-newline
  bindkey -M hx-insert-mc '^[[13;5u'    hx-mc-insert-newline
  bindkey -M hx-insert-mc '^[[27;5;13~' hx-mc-insert-newline
  bindkey -M hx-insert-mc '^M'      accept-line
  bindkey -M hx-insert-mc '^J'      accept-line
  bindkey -M hx-insert-mc '^C'      send-break
  bindkey -M hx-insert-mc '^L'      clear-screen

  local d
  for km in hx-normal hx-select; do
    # Counts
    for d in 1 2 3 4 5 6 7 8 9; do
      bindkey -M $km $d hx-count-digit
    done
    bindkey -M $km '0' hx-count-zero

    # Motions
    bindkey -M $km 'h'     hx-left
    bindkey -M $km 'j'     hx-down
    bindkey -M $km 'k'     hx-up
    bindkey -M $km 'l'     hx-right
    bindkey -M $km '^[[D'  hx-left
    bindkey -M $km '^[OD'  hx-left
    bindkey -M $km '^[[B'  hx-down
    bindkey -M $km '^[OB'  hx-down
    bindkey -M $km '^[[A'  hx-up
    bindkey -M $km '^[OA'  hx-up
    bindkey -M $km '^[[C'  hx-right
    bindkey -M $km '^[OC'  hx-right
    bindkey -M $km 'w'     hx-word-next
    bindkey -M $km 'W'     hx-WORD-next
    bindkey -M $km 'e'     hx-word-end
    bindkey -M $km 'E'     hx-WORD-end
    bindkey -M $km 'b'     hx-word-prev
    bindkey -M $km 'B'     hx-WORD-prev
    bindkey -M $km 'f'     hx-find-next
    bindkey -M $km 't'     hx-till-next
    bindkey -M $km 'F'     hx-find-prev
    bindkey -M $km 'T'     hx-till-prev
    bindkey -M $km '^[.'   hx-repeat-find
    bindkey -M $km 'x'     hx-extend-line
    bindkey -M $km 'X'     hx-line-bounds
    bindkey -M $km '^[x'   hx-shrink-line-bounds
    bindkey -M $km '_'     hx-trim-selections
    bindkey -M $km 'G'     hx-goto-line
    bindkey -M $km '%'     hx-select-all

    # Selection manipulation & mode switching
    bindkey -M $km ';'     hx-collapse
    bindkey -M $km '^[;'   hx-flip
    bindkey -M $km '^[:'   hx-forward
    bindkey -M $km 'v'     hx-toggle-select
    bindkey -M $km '^['    hx-enter-normal

    # Prefix menus
    bindkey -M $km 'g'     hx-prefix-goto
    bindkey -M $km 'm'     hx-prefix-match
    bindkey -M $km ' '     hx-prefix-space

    # Editing
    bindkey -M $km 'i'     hx-insert
    bindkey -M $km 'a'     hx-append
    bindkey -M $km 'I'     hx-insert-bol
    bindkey -M $km 'A'     hx-append-eol
    bindkey -M $km 'o'     hx-open-below
    bindkey -M $km 'O'     hx-open-above
    bindkey -M $km 'd'     hx-delete
    bindkey -M $km '^[d'   hx-delete-noyank
    bindkey -M $km 'c'     hx-change
    bindkey -M $km '^[c'   hx-change-noyank
    bindkey -M $km 'y'     hx-yank
    bindkey -M $km 'p'     hx-paste-after
    bindkey -M $km 'P'     hx-paste-before
    bindkey -M $km 'R'     hx-replace-yank
    bindkey -M $km 'r'     hx-replace-char
    bindkey -M $km '~'     hx-switch-case
    bindkey -M $km '`'     hx-lower-case
    bindkey -M $km '^[`'   hx-upper-case
    bindkey -M $km 'J'     hx-join-lines
    bindkey -M $km '^[J'   hx-join-lines-space
    bindkey -M $km '>'     hx-indent
    bindkey -M $km '<'     hx-unindent
    bindkey -M $km 'u'     hx-undo
    bindkey -M $km 'U'     hx-redo

    # Multi-cursor
    bindkey -M $km 'C'     hx-copy-below
    bindkey -M $km '^[C'   hx-copy-above
    bindkey -M $km 's'     hx-select-regex
    bindkey -M $km 'S'     hx-split-regex
    bindkey -M $km 'K'     hx-keep-regex
    bindkey -M $km '^[K'   hx-remove-regex
    bindkey -M $km '^[s'   hx-split-newlines
    bindkey -M $km '^[-'   hx-merge-selections
    bindkey -M $km ','     hx-keep-primary
    bindkey -M $km '^[,'   hx-remove-primary
    bindkey -M $km '('     hx-rot-pri-prev
    bindkey -M $km ')'     hx-rot-pri-next
    bindkey -M $km '^[('   hx-rot-cnt-prev
    bindkey -M $km '^[)'   hx-rot-cnt-next

    # Search & history
    bindkey -M $km '/'     hx-search-backward
    bindkey -M $km '?'     hx-search-forward
    bindkey -M $km 'n'     hx-search-next
    bindkey -M $km 'N'     hx-search-prev
    bindkey -M $km '^R'    hx-isearch-backward
    bindkey -M $km '^P'    hx-history-prev
    bindkey -M $km '^N'    hx-history-next

    # Shell controls & standard terminal keys (prevents unbound CSI ~ keys leaking '~')
    bindkey -M $km '^M'          accept-line
    bindkey -M $km '^J'          accept-line
    bindkey -M $km '^[^M'        hx-noop
    bindkey -M $km '^[[13;2u'    hx-noop
    bindkey -M $km '^[[27;2;13~' hx-noop
    bindkey -M $km '^[[13;3u'    hx-noop
    bindkey -M $km '^[[27;3;13~' hx-noop
    bindkey -M $km '^[[13;5u'    hx-noop
    bindkey -M $km '^[[27;5;13~' hx-noop
    bindkey -M $km '^[[3~'       hx-delete-noyank
    bindkey -M $km '^[[2~'       hx-noop
    bindkey -M $km '^[[H'        hx-line-start
    bindkey -M $km '^[OH'        hx-line-start
    bindkey -M $km '^[[1~'       hx-line-start
    bindkey -M $km '^[[F'        hx-line-end
    bindkey -M $km '^[OF'        hx-line-end
    bindkey -M $km '^[[4~'       hx-line-end
    bindkey -M $km '^[[5~'       hx-noop
    bindkey -M $km '^[[6~'       hx-noop
    bindkey -M $km '^[[200~'     hx-bracketed-paste
    bindkey -M $km '^L'          clear-screen
    bindkey -M $km '^C'          send-break
    (( $+widgets[edit-command-line] )) && bindkey -M $km '^X^E' hx-edit-command-line
  done

  # Prefix sub-keymaps: any unbound key cancels back to the caller mode.
  for km in hx-goto hx-match hx-match-in hx-match-around hx-space; do
    bindkey -M $km -R '^A'-'^?' hx-prefix-cancel
    bindkey -M $km -R '\M-^@'-'\M-^?' hx-prefix-cancel
  done

  bindkey -M hx-goto 'h' hx-goto-start
  bindkey -M hx-goto 'l' hx-goto-end
  bindkey -M hx-goto 's' hx-goto-nonblank
  bindkey -M hx-goto 'g' hx-goto-first
  bindkey -M hx-goto 'e' hx-goto-last
  bindkey -M hx-goto 'j' hx-goto-down
  bindkey -M hx-goto 'k' hx-goto-up
  bindkey -M hx-goto 'w' hx-goto-word

  bindkey -M hx-match 'm' hx-match-bracket
  bindkey -M hx-match 'i' hx-prefix-min
  bindkey -M hx-match 'a' hx-prefix-maround
  bindkey -M hx-match 's' hx-surround-add
  bindkey -M hx-match 'd' hx-surround-del
  bindkey -M hx-match 'r' hx-surround-rep

  local obj
  for obj in w W p m; do
    bindkey -M hx-match-in     -- "$obj" hx-textobj-inner
    bindkey -M hx-match-around -- "$obj" hx-textobj-around
  done
  local punct=' !"#$%&'\''()*+,-./:;<=>?@[\]^_`{|}~'
  local -i pi
  for (( pi = 1; pi <= $#punct; pi++ )); do
    obj=${punct[$pi]}
    if [[ $obj == '\' ]]; then
      bindkey -M hx-match-in     -- '\\' hx-textobj-inner
      bindkey -M hx-match-around -- '\\' hx-textobj-around
    elif [[ $obj == '^' ]]; then
      bindkey -M hx-match-in     -- '\^' hx-textobj-inner
      bindkey -M hx-match-around -- '\^' hx-textobj-around
    else
      bindkey -M hx-match-in     -- "$obj" hx-textobj-inner
      bindkey -M hx-match-around -- "$obj" hx-textobj-around
    fi
  done

  bindkey -M hx-space 'y' hx-clip-yank
  bindkey -M hx-space 'Y' hx-clip-yank-main
  bindkey -M hx-space 'p' hx-clip-paste-after
  bindkey -M hx-space 'P' hx-clip-paste-before
  bindkey -M hx-space 'R' hx-clip-replace

  # Minibuffer keymap (s / S / K / Alt-K regex prompts).
  bindkey -M hx-minibuffer -R ' '-'~' .self-insert
  bindkey -M hx-minibuffer -R '\M-^@'-'\M-^?' .self-insert
  bindkey -M hx-minibuffer '^M'      .accept-line
  bindkey -M hx-minibuffer '^J'      .accept-line
  bindkey -M hx-minibuffer '^['      .send-break
  bindkey -M hx-minibuffer '^G'      .send-break
  bindkey -M hx-minibuffer '^C'      .send-break
  bindkey -M hx-minibuffer '^?'      .backward-delete-char
  bindkey -M hx-minibuffer '^H'      .backward-delete-char
  bindkey -M hx-minibuffer '^[[3~'   .delete-char
  bindkey -M hx-minibuffer '^[[D'    .backward-char
  bindkey -M hx-minibuffer '^[OD'    .backward-char
  bindkey -M hx-minibuffer '^[[C'    .forward-char
  bindkey -M hx-minibuffer '^[OC'    .forward-char
  bindkey -M hx-minibuffer '^[[A'    hx-noop
  bindkey -M hx-minibuffer '^[OA'    hx-noop
  bindkey -M hx-minibuffer '^[[B'    hx-noop
  bindkey -M hx-minibuffer '^[OB'    hx-noop
  bindkey -M hx-minibuffer '^[[H'    .beginning-of-line
  bindkey -M hx-minibuffer '^[OH'    .beginning-of-line
  bindkey -M hx-minibuffer '^[[1~'   .beginning-of-line
  bindkey -M hx-minibuffer '^[[F'    .end-of-line
  bindkey -M hx-minibuffer '^[OF'    .end-of-line
  bindkey -M hx-minibuffer '^[[4~'   .end-of-line
  bindkey -M hx-minibuffer '^[[2~'   hx-noop
  bindkey -M hx-minibuffer '^[[5~'   hx-noop
  bindkey -M hx-minibuffer '^[[6~'   hx-noop
  bindkey -M hx-minibuffer '^[^M'        hx-noop
  bindkey -M hx-minibuffer '^[[13;2u'    hx-noop
  bindkey -M hx-minibuffer '^[[27;2;13~' hx-noop
  bindkey -M hx-minibuffer '^[[13;3u'    hx-noop
  bindkey -M hx-minibuffer '^[[27;3;13~' hx-noop
  bindkey -M hx-minibuffer '^[[13;5u'    hx-noop
  bindkey -M hx-minibuffer '^[[27;5;13~' hx-noop
  bindkey -M hx-minibuffer '^A'      .beginning-of-line
  bindkey -M hx-minibuffer '^E'      .end-of-line
  bindkey -M hx-minibuffer '^W'      .backward-kill-word
  bindkey -M hx-minibuffer '^U'      .kill-whole-line
  bindkey -M hx-minibuffer '^[[200~' .bracketed-paste

  # Classify widgets for zsh-autosuggestions to avoid motion jitter and stale ghost text.
  typeset -ga ZSH_AUTOSUGGEST_IGNORE_WIDGETS
  typeset -ga ZSH_AUTOSUGGEST_CLEAR_WIDGETS
  ZSH_AUTOSUGGEST_IGNORE_WIDGETS+=(
    'hx-count-*'
    'hx-enter-*'
    'hx-exit-*'
    'hx-toggle-*'
    'hx-prefix-*'
    'hx-left' 'hx-right' 'hx-up' 'hx-down'
    'hx-word-*' 'hx-WORD-*'
    'hx-find-*' 'hx-till-*' 'hx-repeat-find'
    'hx-extend-line' 'hx-line-bounds' 'hx-shrink-line-bounds' 'hx-trim-selections' 'hx-select-all'
    'hx-collapse' 'hx-flip' 'hx-forward'
    'hx-line-start' 'hx-line-end' 'hx-goto-*'
    'hx-match-bracket' 'hx-textobj-*'
    'hx-yank' 'hx-yank-joined' 'hx-clip-yank' 'hx-clip-yank-main' 'hx-clip-yank-joined'
    'hx-noop'
    'hx-insert' 'hx-append' 'hx-insert-bol' 'hx-append-eol'
    'hx-copy-*' 'hx-select-regex' 'hx-split-*' 'hx-keep-regex' 'hx-remove-regex' 'hx-merge-selections'
    'hx-keep-primary' 'hx-remove-primary' 'hx-rot-pri-*'
    'hx-mc-*'
  )
  # zsh-autosuggestions matches CLEAR_WIDGETS by exact widget name (no globs).
  ZSH_AUTOSUGGEST_CLEAR_WIDGETS+=(
    hx-search-backward hx-search-forward hx-search-next hx-search-prev
    hx-isearch-backward hx-history-prev hx-history-next
    hx-delete hx-delete-noyank hx-change hx-change-noyank
    hx-paste-after hx-paste-before hx-replace-yank hx-replace-char
    hx-clip-paste-after hx-clip-paste-before hx-clip-replace
    hx-surround-add hx-surround-del hx-surround-rep
    hx-switch-case hx-lower-case hx-upper-case
    hx-join-lines hx-join-lines-space hx-indent hx-unindent hx-open-below hx-open-above
    hx-rot-cnt-prev hx-rot-cnt-next hx-undo hx-redo
    hx-bracketed-paste hx-edit-command-line
    hx-viins-up hx-viins-down hx-viins-isearch
  )

  autoload -Uz add-zsh-hook
  autoload -Uz add-zle-hook-widget

  zle -N _hx_zle_line_pre_redraw
  zle -N _hx_zle_keymap_select
  zle -N _hx_zle_line_init
  zle -N _hx_zle_line_finish

  add-zle-hook-widget zle-line-pre-redraw _hx_zle_line_pre_redraw
  add-zle-hook-widget zle-keymap-select   _hx_zle_keymap_select
  add-zle-hook-widget zle-line-init       _hx_zle_line_init
  add-zle-hook-widget zle-line-finish     _hx_zle_line_finish

  add-zsh-hook preexec _hx_preexec
  add-zsh-hook precmd  _hx_precmd_anchor
}
