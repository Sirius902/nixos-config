# Editing commands, insert/append/open, yank/paste, clipboard, undo/redo, and multi-cursor insert.

# Probe platform clipboard command once lazily (never forks on startup).
_hx_probe_clipboard() {
  emulate -L zsh
  (( _hx_clipboard_probed )) && return
  _hx_clipboard_probed=1
  if [[ -n ${WAYLAND_DISPLAY:-} ]] && (( $+commands[wl-copy] && $+commands[wl-paste] )); then
    _hx_clipboard_copy='wl-copy'
    _hx_clipboard_paste='wl-paste --no-newline'
  elif (( $+commands[pbcopy] && $+commands[pbpaste] )); then
    _hx_clipboard_copy='pbcopy'
    _hx_clipboard_paste='pbpaste'
  elif [[ -n ${DISPLAY:-} ]] && (( $+commands[xclip] )); then
    _hx_clipboard_copy='xclip -selection clipboard -in'
    _hx_clipboard_paste='xclip -selection clipboard -out'
  elif [[ -n ${DISPLAY:-} ]] && (( $+commands[xsel] )); then
    _hx_clipboard_copy='xsel --clipboard --input'
    _hx_clipboard_paste='xsel --clipboard --output'
  fi
}

_hx_clipboard_write() {
  emulate -L zsh
  _hx_probe_clipboard
  [[ -n $_hx_clipboard_copy ]] || return 1
  print -rn -- "$1" | ${(z)_hx_clipboard_copy} 2>/dev/null
}

_hx_clipboard_read() {
  emulate -L zsh
  _hx_probe_clipboard
  [[ -n $_hx_clipboard_paste ]] || return 1
  # Preserve trailing newlines via sentinel char.
  local raw
  raw=$(${(z)_hx_clipboard_paste} 2>/dev/null; print -n x) || return 1
  REPLY=${raw%x}
}

# Switch into Insert mode with single or multiple insertion positions in _hx_ins_pos.
# Pass $1=0 to skip split-undo (used by `c` which already split before deleting).
_hx_begin_insert() {
  emulate -L zsh
  local -i do_split=${1:-1}
  local -i n=$#_hx_ins_pos len=$#BUFFER

  # Deduplicate and sort insertion offsets ascending, preserving primary.
  if (( n > 1 )); then
    local -a uniq=()
    local -i i p new_pri=1
    for (( i = 1; i <= n; i++ )); do
      p=${_hx_ins_pos[$i]}
      (( p < 0 )) && p=0
      (( p > len )) && p=$len
      if (( $#uniq == 0 || uniq[-1] != p )); then
        uniq+=($p)
      fi
      (( i == _hx_pri )) && new_pri=$#uniq
    done
    _hx_ins_pos=("${uniq[@]}")
    _hx_pri=$new_pri
    n=$#_hx_ins_pos
  fi

  _hx_mode=insert
  _hx_count=0
  _hx_sticky_cols=()

  if (( do_split )) && zle 2>/dev/null; then
    _hx_undo_save
    (( $+UNDO_CHANGE_NO )) && _hx_insert_undo_base=$UNDO_CHANGE_NO
    zle .split-undo
  fi

  if (( n > 1 )); then
    _hx_insert_mc=1
    _hx_clear_autosuggest
    CURSOR=${_hx_ins_pos[$_hx_pri]}
    if zle 2>/dev/null; then
      zle -K hx-insert-mc
    fi
  else
    _hx_insert_mc=0
    local -i p=${_hx_ins_pos[1]:-$CURSOR}
    (( p < 0 )) && p=0
    (( p > len )) && p=$len
    CURSOR=$p
    if zle 2>/dev/null; then
      zle -K viins
    fi
  fi
}

# Enter Normal mode from Insert mode (Esc).
_hx_exit_insert() {
  emulate -L zsh
  local -i len=$#BUFFER

  if (( $+UNDO_CHANGE_NO && _hx_insert_undo_base >= 0 && UNDO_CHANGE_NO > _hx_insert_undo_base )); then
    _hx_undo_jump[$UNDO_CHANGE_NO]=$_hx_insert_undo_base
    _hx_undo_steps[$UNDO_CHANGE_NO]=$(( UNDO_CHANGE_NO - _hx_insert_undo_base ))
  fi
  _hx_insert_undo_base=-1

  if (( _hx_insert_mc )); then
    _hx_insert_mc=0
    local -i n=$#_hx_ins_pos k p ls
    _hx_anc=()
    _hx_hed=()
    for (( k = 1; k <= n; k++ )); do
      p=${_hx_ins_pos[$k]}
      (( p > len )) && p=$len
      _hx_line_start $p; ls=$REPLY
      if (( p > ls )); then
        (( p-- ))
      fi
      _hx_anc[$k]=$p
      _hx_hed[$k]=$(( p + 1 ))
    done
    _hx_ins_pos=()
    _hx_mode=normal
    _hx_normalize
    _hx_undo_save
  else
    local -i p=$CURSOR ls
    _hx_line_start $p; ls=$REPLY
    if (( p > ls )); then
      (( p-- ))
    fi
    _hx_mode=normal
    _hx_reset_single $p
    _hx_undo_save
  fi

  if zle 2>/dev/null; then
    zle -K hx-normal
  fi
}

# i / a / I / A / o / O.
_hx_insert_before() {
  emulate -L zsh
  local -i k n=$#_hx_anc f
  _hx_ins_pos=()
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    _hx_ins_pos[$k]=$f
  done
  _hx_begin_insert 1
}

_hx_append_after() {
  emulate -L zsh
  local -i k n=$#_hx_anc t len=$#BUFFER
  _hx_ins_pos=()
  for (( k = 1; k <= n; k++ )); do
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    _hx_ins_pos[$k]=$t
  done
  _hx_begin_insert 1
}

_hx_insert_line_start() {
  emulate -L zsh
  local -i k n=$#_hx_anc cur ls le p
  _hx_ins_pos=()
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    _hx_line_start $cur; ls=$REPLY
    _hx_line_end $cur; le=$REPLY
    p=$ls
    while (( p < le )) && [[ ${BUFFER[$(( p + 1 ))]} == [[:blank:]] ]]; do
      (( p++ ))
    done
    _hx_ins_pos[$k]=$p
  done
  _hx_begin_insert 1
}

_hx_append_line_end() {
  emulate -L zsh
  local -i k n=$#_hx_anc cur len=$#BUFFER

  # Accept autosuggestion at EOL in single-cursor Normal mode.
  if (( n == 1 )) && [[ $_hx_mode == normal && -n $POSTDISPLAY ]]; then
    _hx_cursor_of ${_hx_anc[1]} ${_hx_hed[1]}
    if (( len > 0 && REPLY >= len - 1 )) || (( len == 0 )); then
      _hx_undo_save
      (( $+UNDO_CHANGE_NO )) && _hx_insert_undo_base=$UNDO_CHANGE_NO
      zle .split-undo 2>/dev/null || true
      BUFFER+=$POSTDISPLAY
      _hx_clear_autosuggest
      _hx_ins_pos=($#BUFFER)
      _hx_begin_insert 0
      return
    fi
  fi

  _hx_ins_pos=()
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    _hx_line_end $cur
    _hx_ins_pos[$k]=$REPLY
  done
  _hx_begin_insert 1
}

# o ($1=below) / O ($1=above): open a new line and enter Insert mode.
_hx_open_line() {
  emulate -L zsh
  local dir=$1
  local -i k n=$#_hx_anc cur pos
  local -a line_pts=()
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    if [[ $dir == below ]]; then
      _hx_line_end $cur; pos=$REPLY
    else
      _hx_line_start $cur; pos=$REPLY
    fi
    if (( $#line_pts == 0 || line_pts[-1] != pos )); then
      line_pts+=($pos)
    fi
  done

  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  local -i m=$#line_pts
  for (( k = 1; k <= m; k++ )); do
    _hx_ed_from[$k]=${line_pts[$k]}
    _hx_ed_to[$k]=${line_pts[$k]}
    _hx_ed_rep[$k]=$'\n'
  done
  (( $+UNDO_CHANGE_NO )) && _hx_insert_undo_base=$UNDO_CHANGE_NO
  _hx_apply_edits 1

  _hx_ins_pos=()
  for (( k = 1; k <= m; k++ )); do
    if [[ $dir == below ]]; then
      _hx_ins_pos[$k]=${_hx_ed_new_to[$k]}
    else
      _hx_ins_pos[$k]=${_hx_ed_new_from[$k]}
    fi
  done
  (( _hx_pri > m )) && _hx_pri=$m
  _hx_begin_insert 0
}

# Yank selections ($1=joined 0|1, $2=clipboard 0|1).
_hx_yank_selections() {
  emulate -L zsh
  local -i joined=${1:-0} to_clip=${2:-0}
  local -i k n=$#_hx_anc f t len=$#BUFFER
  _hx_count=0
  local -a items=()
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    _hx_slice $f $t
    items+=("$REPLY")
  done
  if (( joined )); then
    local merged=${(F)items}
    _hx_yank=("$merged")
    (( to_clip )) && { _hx_clipboard_write "$merged" || true; }
  else
    _hx_yank=("${items[@]}")
    (( to_clip )) && { _hx_clipboard_write "${(F)items}" || true; }
  fi
}

# Yank only the primary selection to the system clipboard (stock Helix Space Y).
_hx_yank_main_clipboard() {
  emulate -L zsh
  local -i f t
  _hx_count=0
  f=$(( _hx_anc[$_hx_pri] < _hx_hed[$_hx_pri] ? _hx_anc[$_hx_pri] : _hx_hed[$_hx_pri] ))
  t=$(( _hx_anc[$_hx_pri] < _hx_hed[$_hx_pri] ? _hx_hed[$_hx_pri] : _hx_anc[$_hx_pri] ))
  _hx_slice $f $t
  _hx_yank=("$REPLY")
  _hx_clipboard_write "$REPLY" || true
}

# Delete selections ($1=yank 1|0, $2=enter_insert 0|1).
_hx_delete_selections() {
  emulate -L zsh
  local -i do_yank=${1:-1} enter_ins=${2:-0}
  _hx_count=0
  _hx_sticky_cols=()

  (( do_yank )) && _hx_yank_selections 0 0

  local -i k n=$#_hx_anc f t len=$#BUFFER
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    _hx_ed_from[$k]=$f
    _hx_ed_to[$k]=$t
    _hx_ed_rep[$k]=''
  done

  if (( enter_ins )) && (( $+UNDO_CHANGE_NO )); then
    _hx_insert_undo_base=$UNDO_CHANGE_NO
  fi
  _hx_apply_edits 1

  if (( enter_ins )); then
    _hx_ins_pos=("${_hx_ed_new_from[@]}")
    _hx_begin_insert 0
  else
    for (( k = 1; k <= n; k++ )); do
      _hx_anc[$k]=${_hx_ed_new_from[$k]}
      _hx_hed[$k]=$(( _hx_ed_new_from[$k] + 1 ))
    done
    _hx_mode=normal
    _hx_normalize
    _hx_undo_save
    zle 2>/dev/null && zle -K hx-normal
  fi
}

# Paste after ($1=after|before|replace, $2=from_clip 0|1).
_hx_paste_selections() {
  emulate -L zsh
  local where=$1
  local -i from_clip=${2:-0} count
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()

  local -a src=()
  if (( from_clip )); then
    _hx_clipboard_read || return
    src=("$REPLY")
  else
    (( $#_hx_yank == 0 )) && return
    src=("${_hx_yank[@]}")
  fi

  local -i n=$#_hx_anc m=$#src k f t len=$#BUFFER step
  local piece repeated
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()

  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    if (( m == 1 )); then
      piece=${src[1]}
    elif (( k <= m )); then
      piece=${src[$k]}
    else
      piece=${src[$m]}
    fi
    repeated=''
    for (( step = 0; step < count; step++ )); do
      repeated+=$piece
    done
    case $where in
      after)
        _hx_ed_from[$k]=$t
        _hx_ed_to[$k]=$t
        ;;
      before)
        _hx_ed_from[$k]=$f
        _hx_ed_to[$k]=$f
        ;;
      replace)
        _hx_ed_from[$k]=$f
        _hx_ed_to[$k]=$t
        ;;
    esac
    _hx_ed_rep[$k]=$repeated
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

# Replace every non-newline character inside selections with $1 (r<ch>).
_hx_replace_chars() {
  emulate -L zsh
  local repl=$1
  local -i n=$#_hx_anc k f t i len=$#BUFFER
  _hx_count=0
  _hx_sticky_cols=()
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()

  local slice out ch
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    _hx_slice $f $t
    slice=$REPLY
    out=''
    for (( i = 1; i <= $#slice; i++ )); do
      ch=${slice[$i]}
      if [[ $ch == $'\n' ]]; then
        out+=$'\n'
      else
        out+=$repl
      fi
    done
    _hx_ed_from[$k]=$f
    _hx_ed_to[$k]=$t
    _hx_ed_rep[$k]=$out
  done

  _hx_apply_edits 1
  for (( k = 1; k <= n; k++ )); do
    if (( _hx_ed_new_to[$k] > _hx_ed_new_from[$k] )); then
      if (( _hx_anc[$k] > _hx_hed[$k] )); then
        _hx_anc[$k]=${_hx_ed_new_to[$k]}
        _hx_hed[$k]=${_hx_ed_new_from[$k]}
      else
        _hx_anc[$k]=${_hx_ed_new_from[$k]}
        _hx_hed[$k]=${_hx_ed_new_to[$k]}
      fi
    fi
  done
  _hx_normalize
  _hx_undo_save
}

# Transform case of selections: $1 = switch | lower | upper.
_hx_transform_case() {
  emulate -L zsh
  local mode=$1
  local -i n=$#_hx_anc k f t i len=$#BUFFER
  _hx_count=0
  _hx_sticky_cols=()
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()

  local slice out ch
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    _hx_slice $f $t
    slice=$REPLY
    case $mode in
      lower) out=${(L)slice} ;;
      upper) out=${(U)slice} ;;
      switch)
        out=''
        for (( i = 1; i <= $#slice; i++ )); do
          ch=${slice[$i]}
          if [[ $ch == [[:lower:]] ]]; then
            out+=${(U)ch}
          elif [[ $ch == [[:upper:]] ]]; then
            out+=${(L)ch}
          else
            out+=$ch
          fi
        done
        ;;
    esac
    _hx_ed_from[$k]=$f
    _hx_ed_to[$k]=$t
    _hx_ed_rep[$k]=$out
  done

  _hx_apply_edits 1
  _hx_normalize
  _hx_undo_save
}

# Join lines (J): joins lines within each selection, or current line with next line.
_hx_join_lines() {
  emulate -L zsh
  local -i len=$#BUFFER
  _hx_count=0
  _hx_sticky_cols=()
  (( len == 0 )) && return

  local -a join_from=() join_to=()
  local -i k n=$#_hx_anc f t p nl end_ws found_nl
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    found_nl=0
    for (( p = f; p < t - 1; p++ )); do
      if [[ ${BUFFER[$(( p + 1 ))]} == $'\n' ]]; then
        found_nl=1
        end_ws=$(( p + 1 ))
        while (( end_ws < len )) && [[ ${BUFFER[$(( end_ws + 1 ))]} == [[:blank:]] ]]; do
          (( end_ws++ ))
        done
        join_from+=($p)
        join_to+=($end_ws)
      fi
    done
    if (( ! found_nl )); then
      _hx_line_end $f; nl=$REPLY
      if (( nl < len )); then
        end_ws=$(( nl + 1 ))
        while (( end_ws < len )) && [[ ${BUFFER[$(( end_ws + 1 ))]} == [[:blank:]] ]]; do
          (( end_ws++ ))
        done
        join_from+=($nl)
        join_to+=($end_ws)
      fi
    fi
  done

  (( $#join_from == 0 )) && return

  # Deduplicate join points (already ascending across disjoint selections).
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= $#join_from; k++ )); do
    if (( $#_hx_ed_from == 0 || _hx_ed_from[-1] != join_from[$k] )); then
      _hx_ed_from+=(${join_from[$k]})
      _hx_ed_to+=(${join_to[$k]})
      _hx_ed_rep+=(' ')
    fi
  done
  _hx_apply_edits 1
  _hx_normalize
  _hx_undo_save
}

# Indent (>) or unindent (<) lines touched by selections by 2 spaces.
_hx_indent_lines() {
  emulate -L zsh
  local dir=$1
  local -i count len=$#BUFFER
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()

  local -a line_starts=()
  local -i k n=$#_hx_anc f t p ls le end_probe
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    _hx_line_start $f; ls=$REPLY
    end_probe=$(( t > f ? t - 1 : f ))
    (( end_probe > len )) && end_probe=$len
    p=$ls
    while (( p <= end_probe )); do
      if (( $#line_starts == 0 || line_starts[-1] != p )); then
        line_starts+=($p)
      fi
      _hx_line_end $p; le=$REPLY
      (( le >= len )) && break
      p=$(( le + 1 ))
    done
  done

  (( $#line_starts == 0 )) && return

  local indent_str=''
  local -i step
  for (( step = 0; step < count; step++ )); do
    indent_str+='  '
  done

  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  local -i m=$#line_starts rm max_rm
  local ch
  for (( k = 1; k <= m; k++ )); do
    ls=${line_starts[$k]}
    if [[ $dir == indent ]]; then
      _hx_ed_from+=($ls)
      _hx_ed_to+=($ls)
      _hx_ed_rep+=("$indent_str")
    else
      rm=0
      max_rm=$(( count * 2 ))
      while (( rm < max_rm && ls + rm < len )); do
        ch=${BUFFER[$(( ls + rm + 1 ))]}
        if [[ $ch == ' ' ]]; then
          (( rm++ ))
        elif [[ $ch == $'\t' ]]; then
          (( rm++ ))
          break
        else
          break
        fi
      done
      if (( rm > 0 )); then
        _hx_ed_from+=($ls)
        _hx_ed_to+=($(( ls + rm )))
        _hx_ed_rep+=('')
      fi
    fi
  done

  (( $#_hx_ed_from == 0 )) && return

  local -a orig_anc=("${_hx_anc[@]}") orig_hed=("${_hx_hed[@]}")
  local -a ed_pos=("${_hx_ed_from[@]}")
  local -a ed_delta=()
  for (( k = 1; k <= $#_hx_ed_from; k++ )); do
    ed_delta[$k]=$(( ${#_hx_ed_rep[$k]} - (_hx_ed_to[$k] - _hx_ed_from[$k]) ))
  done

  _hx_apply_edits 1

  local -i j sa sh
  for (( k = 1; k <= n; k++ )); do
    sa=0; sh=0
    for (( j = 1; j <= $#ed_pos; j++ )); do
      (( ed_pos[$j] <= orig_anc[$k] )) && (( sa += ed_delta[$j] ))
      (( ed_pos[$j] <= orig_hed[$k] )) && (( sh += ed_delta[$j] ))
    done
    _hx_anc[$k]=$(( orig_anc[$k] + sa ))
    _hx_hed[$k]=$(( orig_hed[$k] + sh ))
  done
  _hx_normalize
  _hx_undo_save
}

# Native ZLE undo (u) and redo (U) restoring Helix selection state.
_hx_undo() {
  emulate -L zsh
  local -i count step target nsteps cur_u saved_pri
  local saved_anc saved_hed
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()
  zle 2>/dev/null || return
  for (( step = 0; step < count; step++ )); do
    if (( $+UNDO_CHANGE_NO )) && (( ${+_hx_undo_jump[$UNDO_CHANGE_NO]} )); then
      cur_u=$UNDO_CHANGE_NO
      target=${_hx_undo_jump[$cur_u]}
      nsteps=${_hx_undo_steps[$cur_u]:-1}
      saved_anc="${_hx_anc[*]}"
      saved_hed="${_hx_hed[*]}"
      saved_pri=$_hx_pri
      zle .undo $target || break
      # Record exact reverse-jump metadata so U redoes the whole group atomically.
      _hx_redo_steps[$UNDO_CHANGE_NO]=$nsteps
      _hx_redo_sel_anc[$UNDO_CHANGE_NO]=$saved_anc
      _hx_redo_sel_hed[$UNDO_CHANGE_NO]=$saved_hed
      _hx_redo_sel_pri[$UNDO_CHANGE_NO]=$saved_pri
      # Restore selections saved at the original pre-edit UNDO_CHANGE_NO.
      if (( ${+_hx_undo_anc[$target]} )); then
        _hx_undo_anc[$UNDO_CHANGE_NO]=${_hx_undo_anc[$target]}
        _hx_undo_hed[$UNDO_CHANGE_NO]=${_hx_undo_hed[$target]}
        _hx_undo_pri[$UNDO_CHANGE_NO]=${_hx_undo_pri[$target]}
      fi
    else
      zle .undo || break
    fi
  done
  _hx_undo_restore
}

_hx_redo() {
  emulate -L zsh
  local -i count step nsteps i cur_u saved_pri
  local saved_anc saved_hed
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()
  zle 2>/dev/null || return
  for (( step = 0; step < count; step++ )); do
    if (( $+UNDO_CHANGE_NO )) && (( ${+_hx_redo_steps[$UNDO_CHANGE_NO]} )); then
      cur_u=$UNDO_CHANGE_NO
      nsteps=${_hx_redo_steps[$cur_u]}
      saved_anc=${_hx_redo_sel_anc[$cur_u]}
      saved_hed=${_hx_redo_sel_hed[$cur_u]}
      saved_pri=${_hx_redo_sel_pri[$cur_u]:-1}
      for (( i = 0; i < nsteps; i++ )); do
        zle .redo || break
      done
      _hx_undo_jump[$UNDO_CHANGE_NO]=$cur_u
      _hx_undo_steps[$UNDO_CHANGE_NO]=$nsteps
      _hx_undo_anc[$UNDO_CHANGE_NO]=$saved_anc
      _hx_undo_hed[$UNDO_CHANGE_NO]=$saved_hed
      _hx_undo_pri[$UNDO_CHANGE_NO]=$saved_pri
    else
      zle .redo || break
    fi
  done
  _hx_undo_restore
}

# Multi-cursor Insert mode handlers (delegate directly to builtins in single-cursor mode).
_hx_mc_self_insert() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    zle .self-insert
    return
  fi
  local ch=$KEYS
  local -i k n=$#_hx_ins_pos
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    _hx_ed_from[$k]=${_hx_ins_pos[$k]}
    _hx_ed_to[$k]=${_hx_ins_pos[$k]}
    _hx_ed_rep[$k]=$ch
  done
  _hx_apply_edits 0
  _hx_ins_pos=("${_hx_ed_new_to[@]}")
  CURSOR=${_hx_ins_pos[$_hx_pri]}
}

_hx_mc_backward_delete() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    zle .backward-delete-char
    return
  fi
  local -i k n=$#_hx_ins_pos p
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  local -a idx_map=()
  for (( k = 1; k <= n; k++ )); do
    p=${_hx_ins_pos[$k]}
    if (( p > 0 )); then
      _hx_ed_from+=($(( p - 1 )))
      _hx_ed_to+=($p)
      _hx_ed_rep+=('')
      idx_map+=($k)
    fi
  done
  (( $#_hx_ed_from == 0 )) && return
  _hx_apply_edits 0
  for (( k = 1; k <= $#idx_map; k++ )); do
    _hx_ins_pos[${idx_map[$k]}]=${_hx_ed_new_from[$k]}
  done
  CURSOR=${_hx_ins_pos[$_hx_pri]}
}

_hx_mc_delete_char() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    zle .delete-char
    return
  fi
  local -i k n=$#_hx_ins_pos p len=$#BUFFER
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  local -a idx_map=()
  for (( k = 1; k <= n; k++ )); do
    p=${_hx_ins_pos[$k]}
    if (( p < len )); then
      _hx_ed_from+=($p)
      _hx_ed_to+=($(( p + 1 )))
      _hx_ed_rep+=('')
      idx_map+=($k)
    fi
  done
  (( $#_hx_ed_from == 0 )) && return
  _hx_apply_edits 0
  for (( k = 1; k <= $#idx_map; k++ )); do
    _hx_ins_pos[${idx_map[$k]}]=${_hx_ed_new_from[$k]}
  done
  CURSOR=${_hx_ins_pos[$_hx_pri]}
}

_hx_mc_insert_newline() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    LBUFFER+=$'\n'
    return
  fi
  local -i k n=$#_hx_ins_pos
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    _hx_ed_from[$k]=${_hx_ins_pos[$k]}
    _hx_ed_to[$k]=${_hx_ins_pos[$k]}
    _hx_ed_rep[$k]=$'\n'
  done
  _hx_apply_edits 0
  _hx_ins_pos=("${_hx_ed_new_to[@]}")
  CURSOR=${_hx_ins_pos[$_hx_pri]}
}
