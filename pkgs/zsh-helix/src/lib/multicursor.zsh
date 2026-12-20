# Multi-cursor operations: C/Alt-C, s/S/K/Alt-K, Alt-s, Alt--, ,/Alt-,, (/), Alt-(/Alt-).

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
# $1 = prompt label, $2 = preview mode (select | split | keep | remove | '').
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

# Inspect ERE pattern $1 for unescaped ^ / $ / | outside [...] character classes.
# Sets reply=(has_bol has_eol has_alt no_bol_pat) where no_bol_pat disables ^ at off > 0.
_hx_regex_inspect() {
  emulate -L zsh
  local pat=$1 out='' ch
  local -i i=1 n=$#pat escaped=0 in_br=0 br_start=0 has_bol=0 has_eol=0 has_alt=0
  local sentinel=$'\x01\x02'
  for (( i = 1; i <= n; i++ )); do
    ch=${pat[$i]}
    if (( escaped )); then
      out+=$ch
      escaped=0
      continue
    fi
    if (( in_br )); then
      out+=$ch
      if [[ $ch == ']' ]] && (( i > br_start )); then
        in_br=0
      fi
      continue
    fi
    case $ch in
      '\')
        out+=$ch
        escaped=1
        ;;
      '[')
        out+=$ch
        in_br=1
        br_start=$(( i + 1 ))
        if (( i + 1 <= n )) && [[ ${pat[$(( i + 1 ))]} == '^' ]]; then
          br_start=$(( i + 2 ))
        fi
        ;;
      '^')
        has_bol=1
        out+=$sentinel
        ;;
      '$')
        has_eol=1
        out+=$ch
        ;;
      '|')
        has_alt=1
        out+=$ch
        ;;
      *)
        out+=$ch
        ;;
    esac
  done
  reply=($has_bol $has_eol $has_alt "$out")
}

# Pure match computation for s (select regex inside selections) into _hx_match_anc/_hx_match_hed.
_hx_compute_select_matches() {
  emulate -L zsh
  local buf=$1 pat=$2
  _hx_match_anc=()
  _hx_match_hed=()
  _hx_match_pri=1
  [[ -n $pat ]] || return 1
  [[ $pat != *[[:upper:]]* ]] && setopt nocasematch

  _hx_regex_inspect "$pat"
  local -i has_bol=${reply[1]} has_eol=${reply[2]} has_alt=${reply[3]}
  local no_bol_pat=${reply[4]} cur_pat
  local -i per_line=0
  if (( has_bol || has_eol )) && [[ $pat != *$'\n'* ]]; then
    per_line=1
  fi

  local -i n=$#_hx_anc k f t len=$#buf
  local slice seg rest MATCH
  local -i MBEGIN MEND off m_start m_end l_from l_to l_base l_len

  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( f < 0 )) && f=0
    (( t > len )) && t=$len
    (( f >= t )) && continue

    if (( per_line )); then
      l_from=$f
      while (( l_from < t )); do
        l_to=$l_from
        while (( l_to < t )) && [[ ${buf[$(( l_to + 1 ))]} != $'\n' ]]; do
          (( l_to++ ))
        done
        if (( l_to > l_from )); then
          seg=${buf[$(( l_from + 1 )),$l_to]}
          l_base=$l_from
          l_len=$#seg
          off=0
          while (( off < l_len )); do
            if (( off > 0 && has_bol )); then
              (( ! has_alt )) && break
              cur_pat=$no_bol_pat
            else
              cur_pat=$pat
            fi
            rest=${seg[$(( off + 1 )),-1]}
            [[ $rest =~ $cur_pat ]] 2>/dev/null || break
            if (( MEND < MBEGIN )); then
              (( off++ ))
              continue
            fi
            m_start=$(( l_base + off + MBEGIN - 1 ))
            m_end=$(( l_base + off + MEND ))
            _hx_match_anc+=($m_start)
            _hx_match_hed+=($m_end)
            (( off += MEND ))
          done
        fi
        l_from=$(( l_to + 1 ))
      done
    else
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
    fi
  done

  (( $#_hx_match_anc > 0 ))
}

# Pure match computation for S (split selections on regex) into _hx_match_anc/_hx_match_hed.
_hx_compute_split_matches() {
  emulate -L zsh
  local buf=$1 pat=$2
  _hx_match_anc=()
  _hx_match_hed=()
  _hx_match_pri=1
  [[ -n $pat ]] || return 1
  [[ $pat != *[[:upper:]]* ]] && setopt nocasematch

  _hx_regex_inspect "$pat"
  local -i has_bol=${reply[1]} has_eol=${reply[2]} has_alt=${reply[3]}
  local no_bol_pat=${reply[4]} cur_pat
  local -i per_line=0
  if (( has_bol || has_eol )) && [[ $pat != *$'\n'* ]]; then
    per_line=1
  fi

  local -i n=$#_hx_anc k f t len=$#buf
  local slice seg rest MATCH
  local -i MBEGIN MEND off seg_start m_start m_end l_from l_to l_base l_len

  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( f < 0 )) && f=0
    (( t > len )) && t=$len
    (( f >= t )) && continue
    seg_start=$f

    if (( per_line )); then
      l_from=$f
      while (( l_from < t )); do
        l_to=$l_from
        while (( l_to < t )) && [[ ${buf[$(( l_to + 1 ))]} != $'\n' ]]; do
          (( l_to++ ))
        done
        if (( l_to > l_from )); then
          seg=${buf[$(( l_from + 1 )),$l_to]}
          l_base=$l_from
          l_len=$#seg
          off=0
          while (( off < l_len )); do
            if (( off > 0 && has_bol )); then
              (( ! has_alt )) && break
              cur_pat=$no_bol_pat
            else
              cur_pat=$pat
            fi
            rest=${seg[$(( off + 1 )),-1]}
            [[ $rest =~ $cur_pat ]] 2>/dev/null || break
            if (( MEND < MBEGIN )); then
              (( off++ ))
              continue
            fi
            m_start=$(( l_base + off + MBEGIN - 1 ))
            m_end=$(( l_base + off + MEND ))
            if (( m_start > seg_start )); then
              _hx_match_anc+=($seg_start)
              _hx_match_hed+=($m_start)
            fi
            seg_start=$m_end
            (( off += MEND ))
          done
        fi
        l_from=$(( l_to + 1 ))
      done
    else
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
        if (( m_start > seg_start )); then
          _hx_match_anc+=($seg_start)
          _hx_match_hed+=($m_start)
        fi
        seg_start=$m_end
        (( off += MEND ))
        (( off >= $#slice )) && break
      done
    fi

    if (( seg_start < t )); then
      _hx_match_anc+=($seg_start)
      _hx_match_hed+=($t)
    fi
  done

  (( $#_hx_match_anc > 0 ))
}

# Pure match computation for K (keep) / Alt-K (remove) into _hx_match_anc/_hx_match_hed/_hx_match_pri.
_hx_compute_filter_matches() {
  emulate -L zsh
  local mode=$1 buf=$2 pat=$3
  _hx_match_anc=()
  _hx_match_hed=()
  _hx_match_pri=1
  [[ -n $pat ]] || return 1
  [[ $pat != *[[:upper:]]* ]] && setopt nocasematch

  local -i n=$#_hx_anc k f t len=$#buf matched keep_it pri_set=0
  local slice MATCH
  local -i MBEGIN MEND

  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( f < 0 )) && f=0
    (( t > len )) && t=$len
    if (( f >= t )); then
      slice=''
    else
      slice=${buf[$(( f + 1 )),$t]}
    fi
    matched=0
    [[ $slice =~ $pat ]] 2>/dev/null && matched=1
    if [[ $mode == keep ]]; then
      keep_it=$matched
    else
      keep_it=$(( ! matched ))
    fi
    if (( keep_it )); then
      _hx_match_anc+=(${_hx_anc[$k]})
      _hx_match_hed+=(${_hx_hed[$k]})
      if (( k == _hx_pri )); then
        _hx_match_pri=$#_hx_match_anc
        pri_set=1
      elif (( ! pri_set && k > _hx_pri )); then
        _hx_match_pri=$#_hx_match_anc
        pri_set=1
      fi
    fi
  done

  (( $#_hx_match_anc > 0 )) || return 1
  if (( ! pri_set )); then
    _hx_match_pri=$#_hx_match_anc
  fi
  return 0
}

# Filter selections keeping ($1=keep) or removing ($1=remove) matches for regex $2.
_hx_filter_regex_apply() {
  emulate -L zsh
  _hx_compute_filter_matches "$1" "$BUFFER" "$2" || return 1
  _hx_anc=("${_hx_match_anc[@]}")
  _hx_hed=("${_hx_match_hed[@]}")
  _hx_pri=$_hx_match_pri
  _hx_sticky_cols=()
  (( $#_hx_anc > 1 )) && _hx_clear_autosuggest
  _hx_normalize
  return 0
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

# Interactive widgets for s, S, K, and Alt-K (empty Enter recalls _hx_last_regex).
_hx_select_regex_prompt() {
  emulate -L zsh
  _hx_count=0
  local pat
  if _hx_read_minibuffer 'select: ' select; then
    pat=${REPLY:-$_hx_last_regex}
    if [[ -n $pat ]]; then
      _hx_last_regex=$pat
      if ! _hx_select_regex_apply "$pat"; then
        zle -M "No matches for: $pat"
      fi
    fi
  fi
  return 0
}

_hx_split_regex_prompt() {
  emulate -L zsh
  _hx_count=0
  local pat
  if _hx_read_minibuffer 'split: ' split; then
    pat=${REPLY:-$_hx_last_regex}
    if [[ -n $pat ]]; then
      _hx_last_regex=$pat
      if ! _hx_split_regex_apply "$pat"; then
        zle -M "No matches for: $pat"
      fi
    fi
  fi
  return 0
}

_hx_keep_regex_prompt() {
  emulate -L zsh
  _hx_count=0
  local pat
  if _hx_read_minibuffer 'keep: ' keep; then
    pat=${REPLY:-$_hx_last_regex}
    if [[ -n $pat ]]; then
      _hx_last_regex=$pat
      if ! _hx_filter_regex_apply keep "$pat"; then
        zle -M "No selections matched: $pat"
      fi
    fi
  fi
  return 0
}

_hx_remove_regex_prompt() {
  emulate -L zsh
  _hx_count=0
  local pat
  if _hx_read_minibuffer 'remove: ' remove; then
    pat=${REPLY:-$_hx_last_regex}
    if [[ -n $pat ]]; then
      _hx_last_regex=$pat
      if ! _hx_filter_regex_apply remove "$pat"; then
        zle -M "No selections remaining after: $pat"
      fi
    fi
  fi
  return 0
}

# Split selection on newlines (Alt-s), preserving empty lines and primary selection.
_hx_split_on_newlines() {
  emulate -L zsh
  local -i n=$#_hx_anc k f t len=$#BUFFER p seg_start new_pri=1 pri_set=0 pri_cur
  local -a new_anc=() new_hed=()
  _hx_count=0
  _hx_sticky_cols=()
  _hx_cursor_of ${_hx_anc[$_hx_pri]} ${_hx_hed[$_hx_pri]}
  pri_cur=$REPLY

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
        else
          new_anc+=($p)
          new_hed+=($(( p + 1 )))
        fi
        if (( k == _hx_pri && (! pri_set || (new_anc[-1] <= pri_cur && pri_cur < new_hed[-1])) )); then
          new_pri=$#new_anc
          pri_set=1
        fi
        seg_start=$(( p + 1 ))
      fi
    done
    if (( seg_start < t )); then
      new_anc+=($seg_start)
      new_hed+=($t)
      if (( k == _hx_pri && (! pri_set || (seg_start <= pri_cur && pri_cur < t)) )); then
        new_pri=$#new_anc
        pri_set=1
      fi
    elif (( f == t )); then
      new_anc+=($f)
      new_hed+=($(( f + 1 )))
      (( k == _hx_pri && ! pri_set )) && { new_pri=$#new_anc; pri_set=1; }
    fi
  done

  if (( $#new_anc > 0 )); then
    _hx_anc=("${new_anc[@]}")
    _hx_hed=("${new_hed[@]}")
    _hx_pri=$new_pri
    (( $#_hx_anc > 1 )) && _hx_clear_autosuggest
    _hx_normalize
  fi
  return 0
}

# Merge all selections into one spanning [min_f, max_t) (Alt--).
_hx_merge_selections() {
  emulate -L zsh
  local -i n=$#_hx_anc min_f max_t pri_bwd
  _hx_count=0
  _hx_sticky_cols=()
  (( n <= 1 )) && return 0
  pri_bwd=$(( _hx_anc[$_hx_pri] > _hx_hed[$_hx_pri] ? 1 : 0 ))
  min_f=$(( _hx_anc[1] < _hx_hed[1] ? _hx_anc[1] : _hx_hed[1] ))
  max_t=$(( _hx_anc[$n] < _hx_hed[$n] ? _hx_hed[$n] : _hx_anc[$n] ))
  if (( pri_bwd )); then
    _hx_anc=($max_t)
    _hx_hed=($min_f)
  else
    _hx_anc=($min_f)
    _hx_hed=($max_t)
  fi
  _hx_pri=1
  _hx_normalize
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

  local -a slices=() orig_bwd=()
  for (( k = 1; k <= n; k++ )); do
    orig_bwd[$k]=$(( _hx_anc[$k] > _hx_hed[$k] ? 1 : 0 ))
    f=$(( orig_bwd[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    t=$(( orig_bwd[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    (( t > len )) && t=$len
    _hx_slice $f $t
    slices[$k]=$REPLY
  done

  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    f=$(( orig_bwd[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    t=$(( orig_bwd[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    (( t > len )) && t=$len
    src_idx=$(( ((k - 1 - dir * count) % n + n) % n + 1 ))
    _hx_ed_from[$k]=$f
    _hx_ed_to[$k]=$t
    _hx_ed_rep[$k]=${slices[$src_idx]}
  done

  _hx_apply_edits 1
  for (( k = 1; k <= n; k++ )); do
    if (( _hx_ed_new_to[$k] > _hx_ed_new_from[$k] )); then
      if (( orig_bwd[$k] )); then
        _hx_anc[$k]=${_hx_ed_new_to[$k]}
        _hx_hed[$k]=${_hx_ed_new_from[$k]}
      else
        _hx_anc[$k]=${_hx_ed_new_from[$k]}
        _hx_hed[$k]=${_hx_ed_new_to[$k]}
      fi
    else
      _hx_anc[$k]=${_hx_ed_new_from[$k]}
      _hx_hed[$k]=$(( _hx_ed_new_from[$k] + 1 ))
    fi
  done
  _hx_normalize
  _hx_undo_commit
  return 0
}
