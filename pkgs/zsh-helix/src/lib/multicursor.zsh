# Multi-cursor operations: C/Alt-C, s/S (regex select/split), Alt-s, ,/Alt-,, (/), Alt-(/Alt-).

# Copy primary selection onto next ($1=1) or previous ($1=-1) line (C / Alt-C).
_hx_copy_selection_line() {
  emulate -L zsh
  local -i dir=$1 count len=$#BUFFER
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()

  local -i a=${_hx_anc[$_hx_pri]} h=${_hx_hed[$_hx_pri]}
  local -i f=$(( a < h ? a : h ))
  local -i t=$(( a < h ? h : a ))
  local -i ls le start_col span=$(( t - f ))
  _hx_line_start $f; ls=$REPLY
  start_col=$(( f - ls ))

  local -i cur_ls=$ls cur_le orig_line_len step added=0 line_len nf nt
  _hx_line_end $f; cur_le=$REPLY
  orig_line_len=$(( cur_le - ls ))

  for (( step = 0; step < count; step++ )); do
    while true; do
      if (( dir > 0 )); then
        (( cur_le >= len )) && break 2
        cur_ls=$(( cur_le + 1 ))
        _hx_line_end $cur_ls; cur_le=$REPLY
      else
        (( cur_ls == 0 )) && break 2
        _hx_line_start $(( cur_ls - 1 )); cur_ls=$REPLY
        _hx_line_end $cur_ls; cur_le=$REPLY
      fi
      line_len=$(( cur_le - cur_ls ))
      # Skip lines shorter than the selection start column (and blank lines unless source is blank).
      if (( (orig_line_len == 0 && line_len == 0) || start_col < line_len )); then
        nf=$(( cur_ls + start_col ))
        nt=$(( nf + span ))
        (( nt > cur_le + 1 )) && nt=$(( cur_le + 1 ))
        (( nt <= nf )) && nt=$(( nf + 1 ))
        if (( a > h )); then
          _hx_anc+=($nt)
          _hx_hed+=($nf)
        else
          _hx_anc+=($nf)
          _hx_hed+=($nt)
        fi
        _hx_pri=$#_hx_anc
        added=1
        break
      fi
    done
  done

  (( added )) && _hx_clear_autosuggest
  _hx_normalize
}

# Read a pattern using a clean recursive-edit minibuffer with live buffer preview.
# $1 = prompt label, $2 = preview mode (select | split | '').
# Returns 0 with REPLY=pattern, or non-zero on cancel.
_hx_read_minibuffer() {
  emulate -L zsh
  local prompt_str=$1 mb_mode=${2:-}
  integer savelim=$UNDO_LIMIT_NO changeno=$UNDO_CHANGE_NO stat=1
  REPLY=''

  # Snapshot existing non-helix highlights shifted into PREDISPLAY coordinates.
  _hx_mb_mode=$mb_mode
  _hx_mb_orig_buf=$BUFFER
  _hx_mb_p_off=$#PREDISPLAY
  _hx_mb_base_hl=()
  local entry rest_spec s_tok e_tok
  local -i s_num e_num
  for entry in "${region_highlight[@]}"; do
    [[ $entry == *memo=zsh-helix* ]] && continue
    if [[ $entry == P* ]]; then
      _hx_mb_base_hl+=("${entry% memo=*} memo=zsh-helix")
    else
      s_tok=${entry%% *}
      rest_spec=${entry#* }
      e_tok=${rest_spec%% *}
      rest_spec=${rest_spec#* }
      rest_spec=${rest_spec% memo=*}
      if [[ $s_tok == <-> && $e_tok == <-> ]]; then
        s_num=$(( _hx_mb_p_off + s_tok ))
        e_num=$(( _hx_mb_p_off + e_tok ))
        _hx_mb_base_hl+=("P${s_num} ${e_num} ${rest_spec} memo=zsh-helix")
      fi
    fi
  done

  {
    () {
      local pretext="$PREDISPLAY$LBUFFER$RBUFFER"$'\n'
      local +h LBUFFER=''
      local +h RBUFFER=''
      local +h PREDISPLAY="${pretext}${prompt_str}"
      local +h POSTDISPLAY=''
      local +h -a region_highlight
      _hx_mb_prompt_start=$#pretext
      _hx_mb_prompt_end=$#PREDISPLAY
      region_highlight=("${_hx_mb_base_hl[@]}" "P${_hx_mb_prompt_start} ${_hx_mb_prompt_end} bold memo=zsh-helix")
      local NUMERIC
      unset NUMERIC
      zle .split-undo
      UNDO_LIMIT_NO=$UNDO_CHANGE_NO
      zle .recursive-edit -K hx-minibuffer
      stat=$?
      (( stat == 0 )) && REPLY=$BUFFER
    }
  } always {
    _hx_mb_mode=''
    _hx_mb_orig_buf=''
    _hx_mb_base_hl=()
    zle .undo $changeno
    UNDO_LIMIT_NO=$savelim
  }
  return $stat
}

# Pure match computation for s (select regex inside selections) into _hx_match_anc/_hx_match_hed.
_hx_compute_select_matches() {
  emulate -L zsh
  local buf=$1 pat=$2
  _hx_match_anc=()
  _hx_match_hed=()
  [[ -n $pat ]] || return 1

  local -i n=$#_hx_anc k f t len=$#buf
  local slice rest MATCH
  local -i MBEGIN MEND off m_start m_end

  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( f < 0 )) && f=0
    (( t > len )) && t=$len
    (( f >= t )) && continue
    slice=${buf[$(( f + 1 )),$t]}
    off=0
    while (( off <= $#slice )); do
      rest=${slice[$(( off + 1 )),-1]}
      [[ $rest =~ $pat ]] 2>/dev/null || break
      if (( MEND < MBEGIN )); then
        (( off++ ))
        continue
      fi
      m_start=$(( f + off + MBEGIN - 1 ))
      m_end=$(( f + off + MEND ))
      _hx_match_anc+=($m_start)
      _hx_match_hed+=($m_end)
      (( off += MEND ))
      (( off >= $#slice )) && break
    done
  done

  (( $#_hx_match_anc > 0 ))
}

# Pure match computation for S (split selections on regex) into _hx_match_anc/_hx_match_hed.
_hx_compute_split_matches() {
  emulate -L zsh
  local buf=$1 pat=$2
  _hx_match_anc=()
  _hx_match_hed=()
  [[ -n $pat ]] || return 1

  local -i n=$#_hx_anc k f t len=$#buf
  local slice rest MATCH
  local -i MBEGIN MEND off seg_start m_start m_end

  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( f < 0 )) && f=0
    (( t > len )) && t=$len
    (( f >= t )) && continue
    slice=${buf[$(( f + 1 )),$t]}
    off=0
    seg_start=$f
    while (( off <= $#slice )); do
      rest=${slice[$(( off + 1 )),-1]}
      [[ $rest =~ $pat ]] 2>/dev/null || break
      if (( MEND < MBEGIN )); then
        (( off++ ))
        continue
      fi
      m_start=$(( f + off + MBEGIN - 1 ))
      m_end=$(( f + off + MEND ))
      if (( m_start > seg_start )); then
        _hx_match_anc+=($seg_start)
        _hx_match_hed+=($m_start)
      fi
      seg_start=$m_end
      (( off += MEND ))
      (( off >= $#slice )) && break
    done
    if (( seg_start < t )); then
      _hx_match_anc+=($seg_start)
      _hx_match_hed+=($t)
    fi
  done

  (( $#_hx_match_anc > 0 ))
}

# Select all POSIX ERE regex matches inside each current selection (s).
_hx_select_regex_apply() {
  emulate -L zsh
  _hx_compute_select_matches "$BUFFER" "$1" || return 1
  _hx_anc=("${_hx_match_anc[@]}")
  _hx_hed=("${_hx_match_hed[@]}")
  _hx_pri=1
  _hx_sticky_cols=()
  (( $#_hx_anc > 1 )) && _hx_clear_autosuggest
  _hx_normalize
  return 0
}

# Split each current selection on POSIX ERE regex matches (S).
_hx_split_regex_apply() {
  emulate -L zsh
  _hx_compute_split_matches "$BUFFER" "$1" || return 1
  _hx_anc=("${_hx_match_anc[@]}")
  _hx_hed=("${_hx_match_hed[@]}")
  _hx_pri=1
  _hx_sticky_cols=()
  (( $#_hx_anc > 1 )) && _hx_clear_autosuggest
  _hx_normalize
  return 0
}

# Interactive widgets for s and S.
_hx_select_regex_prompt() {
  emulate -L zsh
  _hx_count=0
  local pat
  if _hx_read_minibuffer 'select: ' select; then
    pat=$REPLY
    if [[ -n $pat ]]; then
      if ! _hx_select_regex_apply "$pat"; then
        zle -M "No matches for: $pat"
      fi
    fi
  fi
}

_hx_split_regex_prompt() {
  emulate -L zsh
  _hx_count=0
  local pat
  if _hx_read_minibuffer 'split: ' split; then
    pat=$REPLY
    if [[ -n $pat ]]; then
      if ! _hx_split_regex_apply "$pat"; then
        zle -M "No matches for: $pat"
      fi
    fi
  fi
}

# Split selection on newlines (Alt-s).
_hx_split_on_newlines() {
  emulate -L zsh
  local -i n=$#_hx_anc k f t len=$#BUFFER p seg_start
  local -a new_anc=() new_hed=()
  _hx_count=0
  _hx_sticky_cols=()

  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    seg_start=$f
    for (( p = f; p < t; p++ )); do
      if [[ ${BUFFER[$(( p + 1 ))]} == $'\n' ]]; then
        if (( p > seg_start )); then
          new_anc+=($seg_start)
          new_hed+=($p)
        fi
        seg_start=$(( p + 1 ))
      fi
    done
    if (( seg_start < t )); then
      new_anc+=($seg_start)
      new_hed+=($t)
    elif (( f == t )); then
      new_anc+=($f)
      new_hed+=($(( f + 1 )))
    fi
  done

  if (( $#new_anc > 0 )); then
    _hx_anc=("${new_anc[@]}")
    _hx_hed=("${new_hed[@]}")
    _hx_pri=1
    (( $#_hx_anc > 1 )) && _hx_clear_autosuggest
    _hx_normalize
  fi
}

# Keep only primary selection (,).
_hx_keep_primary() {
  emulate -L zsh
  _hx_count=0
  _hx_sticky_cols=()
  _hx_anc=(${_hx_anc[$_hx_pri]})
  _hx_hed=(${_hx_hed[$_hx_pri]})
  _hx_pri=1
  _hx_normalize
}

# Remove primary selection (Alt-,).
_hx_remove_primary() {
  emulate -L zsh
  _hx_count=0
  _hx_sticky_cols=()
  local -i n=$#_hx_anc
  (( n <= 1 )) && return
  _hx_anc[$_hx_pri]=()
  _hx_hed[$_hx_pri]=()
  (( _hx_pri > $#_hx_anc )) && _hx_pri=$#_hx_anc
  _hx_normalize
}

# Rotate primary selection backward ($1=-1, '(') or forward ($1=1, ')').
_hx_rotate_primary() {
  emulate -L zsh
  local -i dir=$1 count n=$#_hx_anc
  _hx_take_count
  count=$REPLY
  (( n <= 1 )) && return
  _hx_pri=$(( ((_hx_pri - 1 + dir * count) % n + n) % n + 1 ))
  _hx_normalize
}

# Rotate selection contents backward ($1=-1, Alt-'(') or forward ($1=1, Alt-')').
_hx_rotate_contents() {
  emulate -L zsh
  local -i dir=$1 count n=$#_hx_anc k f t len=$#BUFFER src_idx
  _hx_take_count
  count=$REPLY
  (( n <= 1 )) && return
  _hx_sticky_cols=()

  local -a slices=()
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    _hx_slice $f $t
    slices[$k]=$REPLY
  done

  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    src_idx=$(( ((k - 1 - dir * count) % n + n) % n + 1 ))
    _hx_ed_from[$k]=$f
    _hx_ed_to[$k]=$t
    _hx_ed_rep[$k]=${slices[$src_idx]}
  done

  _hx_apply_edits 1
  for (( k = 1; k <= n; k++ )); do
    if (( _hx_ed_new_to[$k] > _hx_ed_new_from[$k] )); then
      _hx_anc[$k]=${_hx_ed_new_from[$k]}
      _hx_hed[$k]=${_hx_ed_new_to[$k]}
    else
      _hx_anc[$k]=${_hx_ed_new_from[$k]}
      _hx_hed[$k]=$(( _hx_ed_new_from[$k] + 1 ))
    fi
  done
  _hx_normalize
  _hx_undo_save
}
