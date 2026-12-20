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

# Sort ascending and deduplicate _hx_ins_pos, keeping _hx_ins_span/_hx_ins_anc/_hx_pri aligned.
_hx_mc_dedup() {
  emulate -L zsh
  local -i n=$#_hx_ins_pos len=$#BUFFER i j key_p key_aux key_is_pri
  (( n == 0 )) && return 0

  for (( i = 1; i <= n; i++ )); do
    (( _hx_ins_pos[$i] < 0 )) && _hx_ins_pos[$i]=0
    (( _hx_ins_pos[$i] > len )) && _hx_ins_pos[$i]=$len
  done

  if (( n > 1 )); then
    for (( i = 2; i <= n; i++ )); do
      key_p=${_hx_ins_pos[$i]}
      key_is_pri=$(( i == _hx_pri ? 1 : 0 ))
      if [[ $_hx_ins_kind == before ]]; then
        key_aux=${_hx_ins_span[$i]:-1}
      elif [[ $_hx_ins_kind == after ]]; then
        key_aux=${_hx_ins_anc[$i]:--1}
      fi
      j=$(( i - 1 ))
      while (( j >= 1 && _hx_ins_pos[$j] > key_p )); do
        _hx_ins_pos[$(( j + 1 ))]=${_hx_ins_pos[$j]}
        if [[ $_hx_ins_kind == before ]]; then
          _hx_ins_span[$(( j + 1 ))]=${_hx_ins_span[$j]:-1}
        elif [[ $_hx_ins_kind == after ]]; then
          _hx_ins_anc[$(( j + 1 ))]=${_hx_ins_anc[$j]:--1}
        fi
        (( j == _hx_pri )) && _hx_pri=$(( j + 1 ))
        (( j-- ))
      done
      _hx_ins_pos[$(( j + 1 ))]=$key_p
      if [[ $_hx_ins_kind == before ]]; then
        _hx_ins_span[$(( j + 1 ))]=$key_aux
      elif [[ $_hx_ins_kind == after ]]; then
        _hx_ins_anc[$(( j + 1 ))]=$key_aux
      fi
      (( key_is_pri )) && _hx_pri=$(( j + 1 ))
    done

    local -a uniq_p=() uniq_aux=()
    local -i new_pri=1 p
    for (( i = 1; i <= n; i++ )); do
      p=${_hx_ins_pos[$i]}
      if (( $#uniq_p == 0 || uniq_p[-1] != p )); then
        uniq_p+=($p)
        if [[ $_hx_ins_kind == before ]]; then
          uniq_aux+=(${_hx_ins_span[$i]:-1})
        elif [[ $_hx_ins_kind == after ]]; then
          uniq_aux+=(${_hx_ins_anc[$i]:--1})
        fi
        (( i == _hx_pri )) && new_pri=$#uniq_p
      elif (( i == _hx_pri )); then
        new_pri=$#uniq_p
        if [[ $_hx_ins_kind == before ]]; then
          uniq_aux[-1]=${_hx_ins_span[$i]:-1}
        elif [[ $_hx_ins_kind == after ]]; then
          uniq_aux[-1]=${_hx_ins_anc[$i]:--1}
        fi
      fi
    done
    _hx_ins_pos=("${uniq_p[@]}")
    if [[ $_hx_ins_kind == before ]]; then
      _hx_ins_span=("${uniq_aux[@]}")
    elif [[ $_hx_ins_kind == after ]]; then
      _hx_ins_anc=("${uniq_aux[@]}")
    fi
    _hx_pri=$new_pri
  else
    _hx_pri=1
  fi

  CURSOR=${_hx_ins_pos[$_hx_pri]}
  return 0
}

# Switch into Insert mode with single or multiple insertion positions in _hx_ins_pos.
# $1 = do_split (1=begin undo tx, 0=reuse open tx), $2 = kind (point | before | after).
_hx_begin_insert() {
  emulate -L zsh
  local -i do_split=${1:-1}
  local kind=${2:-point}
  local -i len=$#BUFFER

  _hx_ins_kind=$kind
  if (( $#_hx_ins_pos > 0 )); then
    _hx_mc_dedup
  fi

  local -i n=$#_hx_ins_pos
  if (( do_split )); then
    _hx_undo_begin
  fi

  _hx_mode=insert
  _hx_count=0
  _hx_sticky_cols=()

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
    if [[ $_hx_ins_kind == after ]] && (( ${_hx_ins_anc[1]:--1} < 0 )); then
      _hx_ins_kind=point
    fi
    if [[ $_hx_ins_kind == before ]]; then
      _hx_ins_orig_span=${_hx_ins_span[1]:-1}
      _hx_ins_orig_left=''
      if (( p < len )); then
        _hx_ins_orig_right=${BUFFER[$(( p + 1 )),-1]}
      else
        _hx_ins_orig_right=''
      fi
    elif [[ $_hx_ins_kind == after ]]; then
      _hx_ins_orig_f=${_hx_ins_anc[1]}
      if (( _hx_ins_orig_f > 0 )); then
        _hx_ins_orig_left=${BUFFER[1,$_hx_ins_orig_f]}
      else
        _hx_ins_orig_left=''
      fi
      if (( p < len )); then
        _hx_ins_orig_right=${BUFFER[$(( p + 1 )),-1]}
      else
        _hx_ins_orig_right=''
      fi
    else
      _hx_ins_orig_left=''
      _hx_ins_orig_right=''
    fi
    CURSOR=$p
    _hx_ins_prev_len=$len
    _hx_ins_prev_cur=$p
    if zle 2>/dev/null; then
      zle -K viins
    fi
  fi
  return 0
}

# Enter Normal mode from Insert mode (Esc) matching stock Helix selection semantics.
_hx_exit_insert() {
  emulate -L zsh
  local -i len=$#BUFFER

  if (( _hx_insert_mc )); then
    _hx_insert_mc=0
    local -i n=$#_hx_ins_pos k p a sp
    _hx_anc=()
    _hx_hed=()
    for (( k = 1; k <= n; k++ )); do
      p=${_hx_ins_pos[$k]}
      (( p < 0 )) && p=0
      (( p > len )) && p=$len
      if [[ $_hx_ins_kind == before ]]; then
        sp=${_hx_ins_span[$k]:-1}
        (( sp < 1 )) && sp=1
        _hx_anc[$k]=$(( p + sp ))
        _hx_hed[$k]=$p
      elif [[ $_hx_ins_kind == after ]]; then
        a=${_hx_ins_anc[$k]:--1}
        if (( a >= 0 && p > a )); then
          _hx_anc[$k]=$a
          _hx_hed[$k]=$p
        else
          _hx_anc[$k]=$p
          _hx_hed[$k]=$(( p + 1 ))
        fi
      else
        _hx_anc[$k]=$p
        _hx_hed[$k]=$(( p + 1 ))
      fi
    done
    _hx_ins_pos=()
    _hx_mode=normal
    _hx_normalize
  else
    local -i p=$CURSOR rlen=$#_hx_ins_orig_right restored=0
    (( p < 0 )) && p=0
    (( p > len )) && p=$len
    if [[ $_hx_ins_kind == before ]]; then
      if (( len - p == rlen && _hx_ins_orig_span >= 1 )) && ( (( rlen == 0 )) || [[ ${BUFFER[$(( p + 1 )),-1]} == $_hx_ins_orig_right ]] ); then
        _hx_anc=($(( p + _hx_ins_orig_span )))
        _hx_hed=($p)
        _hx_pri=1
        _hx_sticky_cols=()
        _hx_count=0
        _hx_mode=normal
        _hx_normalize
        restored=1
      fi
    elif [[ $_hx_ins_kind == after ]]; then
      if (( len - p == rlen && p > _hx_ins_orig_f )) && ( (( rlen == 0 )) || [[ ${BUFFER[$(( p + 1 )),-1]} == $_hx_ins_orig_right ]] ) && ( (( _hx_ins_orig_f == 0 )) || [[ ${BUFFER[1,$_hx_ins_orig_f]} == $_hx_ins_orig_left ]] ); then
        _hx_anc=($_hx_ins_orig_f)
        _hx_hed=($p)
        _hx_pri=1
        _hx_sticky_cols=()
        _hx_count=0
        _hx_mode=normal
        _hx_normalize
        restored=1
      fi
    fi
    if (( ! restored )); then
      _hx_mode=normal
      _hx_reset_single $p
    fi
  fi

  _hx_ins_kind=point
  _hx_ins_span=()
  _hx_ins_anc=()
  _hx_ins_orig_left=''
  _hx_ins_orig_right=''
  _hx_undo_commit

  if zle 2>/dev/null; then
    zle -K hx-normal
  fi
  return 0
}

# i / a / I / A / o / O.
_hx_insert_before() {
  emulate -L zsh
  local -i k n=$#_hx_anc f t max_off=$(( $#BUFFER + 1 ))
  _hx_ins_pos=()
  _hx_ins_span=()
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > max_off )) && t=$max_off
    _hx_ins_pos[$k]=$f
    _hx_ins_span[$k]=$(( t > f ? t - f : 1 ))
  done
  _hx_begin_insert 1 before
}

_hx_append_after() {
  emulate -L zsh
  local -i k n=$#_hx_anc f t len=$#BUFFER
  _hx_ins_pos=()
  _hx_ins_anc=()
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    if (( f >= len )); then
      _hx_ins_pos[$k]=$len
      _hx_ins_anc[$k]=-1
    else
      _hx_ins_pos[$k]=$t
      _hx_ins_anc[$k]=$f
    fi
  done
  _hx_begin_insert 1 after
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
  _hx_begin_insert 1 point
}

_hx_append_line_end() {
  emulate -L zsh
  local -i k n=$#_hx_anc cur len=$#BUFFER

  # Accept autosuggestion at EOL in single-cursor Normal mode.
  if (( n == 1 )) && [[ $_hx_mode == normal && -n $POSTDISPLAY ]]; then
    _hx_cursor_of ${_hx_anc[1]} ${_hx_hed[1]}
    if (( len > 0 && REPLY >= len - 1 )) || (( len == 0 )); then
      _hx_undo_begin
      BUFFER+=$POSTDISPLAY
      _hx_clear_autosuggest
      _hx_ins_pos=($#BUFFER)
      _hx_begin_insert 0 point
      return 0
    fi
  fi

  _hx_ins_pos=()
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    _hx_line_end $cur
    _hx_ins_pos[$k]=$REPLY
  done
  _hx_begin_insert 1 point
}

# o ($1=below) / O ($1=above): open a new auto-indented line and enter Insert mode.
_hx_open_line() {
  emulate -L zsh
  local dir=$1
  local -i k n=$#_hx_anc cur ls le pos p new_pri=1
  local -a line_pts=() line_indents=()
  local ind
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    _hx_line_start $cur; ls=$REPLY
    _hx_line_end $cur; le=$REPLY
    if [[ $dir == below ]]; then
      pos=$le
    else
      pos=$ls
    fi
    if (( $#line_pts == 0 || line_pts[-1] != pos )); then
      p=$ls
      while (( p < le )) && [[ ${BUFFER[$(( p + 1 ))]} == [[:blank:]] ]]; do
        (( p++ ))
      done
      if (( p > ls )); then
        ind=${BUFFER[$(( ls + 1 )),$p]}
      else
        ind=''
      fi
      line_pts+=($pos)
      line_indents+=("$ind")
    fi
    (( k == _hx_pri )) && new_pri=$#line_pts
  done

  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  local -i m=$#line_pts
  for (( k = 1; k <= m; k++ )); do
    _hx_ed_from[$k]=${line_pts[$k]}
    _hx_ed_to[$k]=${line_pts[$k]}
    if [[ $dir == below ]]; then
      _hx_ed_rep[$k]=$'\n'"${line_indents[$k]}"
    else
      _hx_ed_rep[$k]="${line_indents[$k]}"$'\n'
    fi
  done
  _hx_undo_begin
  _hx_apply_edits 0

  _hx_ins_pos=()
  for (( k = 1; k <= m; k++ )); do
    if [[ $dir == below ]]; then
      _hx_ins_pos[$k]=${_hx_ed_new_to[$k]}
    else
      _hx_ins_pos[$k]=$(( _hx_ed_new_from[$k] + ${#line_indents[$k]} ))
    fi
  done
  _hx_pri=$new_pri
  _hx_begin_insert 0 point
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

  local -i k n=$#_hx_anc f t len=$#BUFFER any_nonempty=0
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    (( f < t )) && any_nonempty=1
    _hx_ed_from[$k]=$f
    _hx_ed_to[$k]=$t
    _hx_ed_rep[$k]=''
  done

  if (( ! enter_ins && ! any_nonempty )); then
    _hx_mode=normal
    if zle 2>/dev/null; then
      zle -K hx-normal
    fi
    return 0
  fi

  (( do_yank && any_nonempty )) && _hx_yank_selections 0 0

  if (( enter_ins )); then
    _hx_undo_begin
    _hx_apply_edits 0
    _hx_ins_pos=("${_hx_ed_new_from[@]}")
    _hx_begin_insert 0 point
  else
    _hx_apply_edits 1
    for (( k = 1; k <= n; k++ )); do
      _hx_anc[$k]=${_hx_ed_new_from[$k]}
      _hx_hed[$k]=$(( _hx_ed_new_from[$k] + 1 ))
    done
    _hx_mode=normal
    _hx_normalize
    _hx_undo_commit
    if zle 2>/dev/null; then
      zle -K hx-normal
    fi
  fi
  return 0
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
    _hx_clipboard_read || return 0
    src=("$REPLY")
  else
    (( $#_hx_yank == 0 )) && return 0
    src=("${_hx_yank[@]}")
  fi

  local -i n=$#_hx_anc m=$#src k f t len=$#BUFFER step le end_probe
  local -a orig_bwd=() linewise_mode=()
  local piece repeated
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()

  for (( k = 1; k <= n; k++ )); do
    orig_bwd[$k]=$(( _hx_anc[$k] > _hx_hed[$k] ? 1 : 0 ))
    linewise_mode[$k]=0
    f=$(( orig_bwd[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    t=$(( orig_bwd[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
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
        if [[ $repeated == *$'\n' ]]; then
          if (( len == 0 )); then
            _hx_ed_from[$k]=0
            _hx_ed_to[$k]=0
            _hx_ed_rep[$k]=${repeated%$'\n'}
            linewise_mode[$k]=2
          else
            end_probe=$(( t > f ? t - 1 : f ))
            (( end_probe > len )) && end_probe=$len
            _hx_line_end $end_probe; le=$REPLY
            if (( le < len )); then
              _hx_ed_from[$k]=$(( le + 1 ))
              _hx_ed_to[$k]=$(( le + 1 ))
              _hx_ed_rep[$k]=$repeated
            else
              _hx_ed_from[$k]=$len
              _hx_ed_to[$k]=$len
              _hx_ed_rep[$k]=$'\n'"${repeated%$'\n'}"
              linewise_mode[$k]=1
            fi
          fi
        else
          _hx_ed_from[$k]=$t
          _hx_ed_to[$k]=$t
          _hx_ed_rep[$k]=$repeated
        fi
        ;;
      before)
        if [[ $repeated == *$'\n' ]]; then
          if (( len == 0 )); then
            _hx_ed_from[$k]=0
            _hx_ed_to[$k]=0
            _hx_ed_rep[$k]=${repeated%$'\n'}
            linewise_mode[$k]=2
          else
            _hx_line_start $f
            _hx_ed_from[$k]=$REPLY
            _hx_ed_to[$k]=$REPLY
            _hx_ed_rep[$k]=$repeated
          fi
        else
          _hx_ed_from[$k]=$f
          _hx_ed_to[$k]=$f
          _hx_ed_rep[$k]=$repeated
        fi
        ;;
      replace)
        _hx_ed_from[$k]=$f
        _hx_ed_to[$k]=$t
        _hx_ed_rep[$k]=$repeated
        ;;
    esac
  done

  _hx_apply_edits 1
  for (( k = 1; k <= n; k++ )); do
    if (( linewise_mode[$k] == 1 )); then
      _hx_anc[$k]=$(( _hx_ed_new_from[$k] + 1 ))
      _hx_hed[$k]=$(( _hx_ed_new_to[$k] + 1 ))
    elif (( linewise_mode[$k] == 2 )); then
      _hx_anc[$k]=${_hx_ed_new_from[$k]}
      _hx_hed[$k]=$(( _hx_ed_new_to[$k] + 1 ))
    elif (( _hx_ed_new_to[$k] > _hx_ed_new_from[$k] )); then
      if [[ $where == replace ]] && (( orig_bwd[$k] )); then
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
  _hx_undo_commit
  return 0
}

# Transform case of selections: $1 = switch | lower | upper.
_hx_transform_case() {
  emulate -L zsh
  local mode=$1
  local -i n=$#_hx_anc k f t i len=$#BUFFER
  local -a orig_bwd=()
  _hx_count=0
  _hx_sticky_cols=()
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()

  local slice out ch
  for (( k = 1; k <= n; k++ )); do
    orig_bwd[$k]=$(( _hx_anc[$k] > _hx_hed[$k] ? 1 : 0 ))
    f=$(( orig_bwd[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    t=$(( orig_bwd[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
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
  for (( k = 1; k <= n; k++ )); do
    if (( _hx_ed_new_to[$k] > _hx_ed_new_from[$k] )); then
      if (( orig_bwd[$k] )); then
        _hx_anc[$k]=${_hx_ed_new_to[$k]}
        _hx_hed[$k]=${_hx_ed_new_from[$k]}
      else
        _hx_anc[$k]=${_hx_ed_new_from[$k]}
        _hx_hed[$k]=${_hx_ed_new_to[$k]}
      fi
    fi
  done
  _hx_normalize
  _hx_undo_commit
  return 0
}

# Join lines (J when $1=0, Alt-J selecting inserted spaces when $1=1).
_hx_join_lines() {
  emulate -L zsh
  local -i select_space=${1:-0} len=$#BUFFER
  _hx_count=0
  _hx_sticky_cols=()
  (( len == 0 )) && return 0

  local -a join_from=() join_to=() join_rep=()
  local -i k n=$#_hx_anc f t p nl end_ws found_nl
  local rep_ch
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
        if (( end_ws >= len )) || [[ ${BUFFER[$(( end_ws + 1 ))]} == $'\n' ]]; then
          rep_ch=''
        else
          rep_ch=' '
        fi
        join_from+=($p)
        join_to+=($end_ws)
        join_rep+=("$rep_ch")
      fi
    done
    if (( ! found_nl )); then
      _hx_line_end $f; nl=$REPLY
      if (( nl < len )); then
        end_ws=$(( nl + 1 ))
        while (( end_ws < len )) && [[ ${BUFFER[$(( end_ws + 1 ))]} == [[:blank:]] ]]; do
          (( end_ws++ ))
        done
        if (( end_ws >= len )) || [[ ${BUFFER[$(( end_ws + 1 ))]} == $'\n' ]]; then
          rep_ch=''
        else
          rep_ch=' '
        fi
        join_from+=($nl)
        join_to+=($end_ws)
        join_rep+=("$rep_ch")
      fi
    fi
  done

  (( $#join_from == 0 )) && return 0

  # Deduplicate join points (already ascending across disjoint selections).
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= $#join_from; k++ )); do
    if (( $#_hx_ed_from == 0 || _hx_ed_from[-1] != join_from[$k] )); then
      _hx_ed_from+=(${join_from[$k]})
      _hx_ed_to+=(${join_to[$k]})
      _hx_ed_rep+=("${join_rep[$k]}")
    fi
  done

  local -a orig_anc=("${_hx_anc[@]}") orig_hed=("${_hx_hed[@]}")
  local -a ed_f=("${_hx_ed_from[@]}") ed_t=("${_hx_ed_to[@]}") ed_rlen=()
  for (( k = 1; k <= $#_hx_ed_from; k++ )); do
    ed_rlen[$k]=${#_hx_ed_rep[$k]}
  done
  _hx_apply_edits 1

  local -i used_space_sels=0
  if (( select_space )); then
    local -a sp_anc=() sp_hed=()
    for (( k = 1; k <= $#_hx_ed_new_from; k++ )); do
      if (( _hx_ed_new_to[$k] > _hx_ed_new_from[$k] )); then
        sp_anc+=(${_hx_ed_new_from[$k]})
        sp_hed+=(${_hx_ed_new_to[$k]})
      fi
    done
    if (( $#sp_anc > 0 )); then
      _hx_anc=("${sp_anc[@]}")
      _hx_hed=("${sp_hed[@]}")
      _hx_pri=1
      used_space_sels=1
    fi
  fi
  if (( ! used_space_sels )); then
    local -i j m=$#ed_f jf jt rlen sa sh oa oh
    for (( k = 1; k <= n; k++ )); do
      oa=${orig_anc[$k]}
      oh=${orig_hed[$k]}
      sa=0; sh=0
      for (( j = 1; j <= m; j++ )); do
        jf=${ed_f[$j]}
        jt=${ed_t[$j]}
        rlen=${ed_rlen[$j]}
        if (( oa >= jt )); then
          (( sa += rlen - (jt - jf) ))
        elif (( oa > jf )); then
          (( sa += jf + rlen - oa ))
        fi
        if (( oh >= jt )); then
          (( sh += rlen - (jt - jf) ))
        elif (( oh > jf )); then
          (( sh += jf + rlen - oh ))
        fi
      done
      _hx_anc[$k]=$(( oa + sa ))
      _hx_hed[$k]=$(( oh + sh ))
    done
  fi
  _hx_normalize
  _hx_undo_commit
  return 0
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

  (( $#line_starts == 0 )) && return 0

  local indent_str=''
  local -i step
  for (( step = 0; step < count; step++ )); do
    indent_str+='  '
  done

  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  local -i m=$#line_starts rm sp_in_step
  local ch
  for (( k = 1; k <= m; k++ )); do
    ls=${line_starts[$k]}
    if [[ $dir == indent ]]; then
      _hx_line_end $ls; le=$REPLY
      _hx_line_is_blank $ls $le && continue
      _hx_ed_from+=($ls)
      _hx_ed_to+=($ls)
      _hx_ed_rep+=("$indent_str")
    else
      rm=0
      for (( step = 0; step < count; step++ )); do
        (( ls + rm >= len )) && break
        ch=${BUFFER[$(( ls + rm + 1 ))]}
        if [[ $ch == $'\t' ]]; then
          (( rm++ ))
        elif [[ $ch == ' ' ]]; then
          sp_in_step=0
          while (( sp_in_step < 2 && ls + rm < len )); do
            ch=${BUFFER[$(( ls + rm + 1 ))]}
            if [[ $ch == ' ' ]]; then
              (( rm++ ))
              (( sp_in_step++ ))
            elif [[ $ch == $'\t' ]]; then
              (( rm++ ))
              break
            else
              break
            fi
          done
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

  (( $#_hx_ed_from == 0 )) && return 0

  local -a orig_anc=("${_hx_anc[@]}") orig_hed=("${_hx_hed[@]}")
  local -a ed_f=("${_hx_ed_from[@]}") ed_t=("${_hx_ed_to[@]}") ed_rlen=()
  for (( k = 1; k <= $#_hx_ed_from; k++ )); do
    ed_rlen[$k]=${#_hx_ed_rep[$k]}
  done

  _hx_apply_edits 1

  local -i j ef et rlen dlen sa sh oa oh
  for (( k = 1; k <= n; k++ )); do
    oa=${orig_anc[$k]}
    oh=${orig_hed[$k]}
    sa=0; sh=0
    for (( j = 1; j <= $#ed_f; j++ )); do
      ef=${ed_f[$j]}
      et=${ed_t[$j]}
      rlen=${ed_rlen[$j]}
      dlen=$(( et - ef ))
      if (( oa >= et )); then
        if (( dlen > 0 || rlen > 0 )); then
          (( sa += rlen - dlen ))
        fi
      elif (( oa > ef )); then
        (( sa += ef - oa ))
      fi
      if (( oh >= et )); then
        if (( dlen > 0 || rlen > 0 )); then
          (( sh += rlen - dlen ))
        fi
      elif (( oh > ef )); then
        (( sh += ef - oh ))
      fi
    done
    _hx_anc[$k]=$(( oa + sa ))
    _hx_hed[$k]=$(( oh + sh ))
  done
  _hx_normalize
  _hx_undo_commit
  return 0
}

# Helix undo (u) and redo (U) backed by explicit pre/post snapshot stacks.
_hx_undo() {
  emulate -L zsh
  local -i count step moved=0
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()
  for (( step = 0; step < count; step++ )); do
    (( $#_hx_u_pre_buf == 0 )) && break
    _hx_r_pre_buf+=("${_hx_u_pre_buf[-1]}")
    _hx_r_pre_anc+=("${_hx_u_pre_anc[-1]}")
    _hx_r_pre_hed+=("${_hx_u_pre_hed[-1]}")
    _hx_r_pre_pri+=(${_hx_u_pre_pri[-1]})
    _hx_r_post_buf+=("${_hx_u_post_buf[-1]}")
    _hx_r_post_anc+=("${_hx_u_post_anc[-1]}")
    _hx_r_post_hed+=("${_hx_u_post_hed[-1]}")
    _hx_r_post_pri+=(${_hx_u_post_pri[-1]})

    _hx_u_pre_buf[-1]=();  _hx_u_pre_anc[-1]=();  _hx_u_pre_hed[-1]=();  _hx_u_pre_pri[-1]=()
    _hx_u_post_buf[-1]=(); _hx_u_post_anc[-1]=(); _hx_u_post_hed[-1]=(); _hx_u_post_pri[-1]=()

    BUFFER=${_hx_r_pre_buf[-1]}
    _hx_anc=(${(s: :)_hx_r_pre_anc[-1]})
    _hx_hed=(${(s: :)_hx_r_pre_hed[-1]})
    _hx_pri=${_hx_r_pre_pri[-1]}
    moved=1
  done
  (( moved )) && _hx_normalize
  return 0
}

_hx_redo() {
  emulate -L zsh
  local -i count step moved=0
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()
  for (( step = 0; step < count; step++ )); do
    (( $#_hx_r_post_buf == 0 )) && break
    _hx_u_pre_buf+=("${_hx_r_pre_buf[-1]}")
    _hx_u_pre_anc+=("${_hx_r_pre_anc[-1]}")
    _hx_u_pre_hed+=("${_hx_r_pre_hed[-1]}")
    _hx_u_pre_pri+=(${_hx_r_pre_pri[-1]})
    _hx_u_post_buf+=("${_hx_r_post_buf[-1]}")
    _hx_u_post_anc+=("${_hx_r_post_anc[-1]}")
    _hx_u_post_hed+=("${_hx_r_post_hed[-1]}")
    _hx_u_post_pri+=(${_hx_r_post_pri[-1]})

    _hx_r_pre_buf[-1]=();  _hx_r_pre_anc[-1]=();  _hx_r_pre_hed[-1]=();  _hx_r_pre_pri[-1]=()
    _hx_r_post_buf[-1]=(); _hx_r_post_anc[-1]=(); _hx_r_post_hed[-1]=(); _hx_r_post_pri[-1]=()

    BUFFER=${_hx_u_post_buf[-1]}
    _hx_anc=(${(s: :)_hx_u_post_anc[-1]})
    _hx_hed=(${(s: :)_hx_u_post_hed[-1]})
    _hx_pri=${_hx_u_post_pri[-1]}
    moved=1
  done
  (( moved )) && _hx_normalize
  return 0
}

# Apply disjoint multi-cursor Insert edits, shift every cursor, anchor & span, and deduplicate.
# $1 = insert | delete; $2.. = owner cursor index for each edit in _hx_ed_*.
_hx_mc_apply_and_sync() {
  emulate -L zsh
  local kind=$1
  shift
  local -a owners=("$@")
  local -i n=$#_hx_ins_pos m=$#_hx_ed_from k j ef et rlen dlen sh sa se oa oe op own_ed new_sp
  local -a orig_pos=("${_hx_ins_pos[@]}")
  local -a orig_anc=("${_hx_ins_anc[@]}")
  local -a orig_span=("${_hx_ins_span[@]}")
  local -a ed_f=("${_hx_ed_from[@]}") ed_t=("${_hx_ed_to[@]}") ed_rlen=()
  for (( j = 1; j <= m; j++ )); do
    ed_rlen[$j]=${#_hx_ed_rep[$j]}
  done

  _hx_apply_edits 0

  for (( k = 1; k <= n; k++ )); do
    op=${orig_pos[$k]}
    own_ed=0
    for (( j = 1; j <= m; j++ )); do
      if (( owners[$j] == k )); then
        own_ed=$j
        break
      fi
    done
    if (( own_ed > 0 )); then
      if [[ $kind == insert ]]; then
        _hx_ins_pos[$k]=${_hx_ed_new_to[$own_ed]}
      else
        _hx_ins_pos[$k]=${_hx_ed_new_from[$own_ed]}
      fi
    else
      sh=0
      for (( j = 1; j <= m; j++ )); do
        ef=${ed_f[$j]}
        et=${ed_t[$j]}
        rlen=${ed_rlen[$j]}
        dlen=$(( et - ef ))
        if (( op >= et )); then
          (( sh += rlen - dlen ))
        elif (( op > ef )); then
          (( sh += ef - op ))
        fi
      done
      _hx_ins_pos[$k]=$(( op + sh ))
    fi

    if [[ $_hx_ins_kind == before ]]; then
      oe=$(( op + ${orig_span[$k]:-1} ))
      se=0
      for (( j = 1; j <= m; j++ )); do
        ef=${ed_f[$j]}
        et=${ed_t[$j]}
        rlen=${ed_rlen[$j]}
        dlen=$(( et - ef ))
        if (( oe >= et )); then
          if (( ef < oe )); then
            (( se += rlen - dlen ))
          fi
        elif (( oe > ef )); then
          (( se += ef - oe ))
        fi
      done
      new_sp=$(( oe + se - _hx_ins_pos[$k] ))
      (( new_sp < 1 )) && new_sp=1
      _hx_ins_span[$k]=$new_sp
    elif [[ $_hx_ins_kind == after ]] && (( ${orig_anc[$k]:--1} >= 0 )); then
      oa=${orig_anc[$k]}
      sa=0
      for (( j = 1; j <= m; j++ )); do
        ef=${ed_f[$j]}
        et=${ed_t[$j]}
        rlen=${ed_rlen[$j]}
        dlen=$(( et - ef ))
        if (( oa >= et )); then
          if (( ef < oa || (ef == oa && owners[$j] < k) )); then
            (( sa += rlen - dlen ))
          fi
        elif (( oa > ef )); then
          (( sa += ef - oa ))
        fi
      done
      _hx_ins_anc[$k]=$(( oa + sa ))
      if (( _hx_ins_pos[$k] <= _hx_ins_anc[$k] )); then
        _hx_ins_anc[$k]=-1
      fi
    fi
  done

  _hx_mc_dedup
  return 0
}

# Insert string $1 at every multi-cursor Insert position.
_hx_mc_insert_text() {
  emulate -L zsh
  local text=$1
  local -i k n=$#_hx_ins_pos
  local -a owners=()
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    _hx_ed_from[$k]=${_hx_ins_pos[$k]}
    _hx_ed_to[$k]=${_hx_ins_pos[$k]}
    _hx_ed_rep[$k]=$text
    owners[$k]=$k
  done
  _hx_mc_apply_and_sync insert "${owners[@]}"
}

# Multi-cursor Insert mode edit handlers (edit handlers delegate to builtins in single-cursor mode).
_hx_mc_self_insert() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    zle .self-insert
    return 0
  fi
  _hx_mc_insert_text "$KEYS"
}

_hx_mc_insert_tab() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    LBUFFER+=$'\t'
    return 0
  fi
  _hx_mc_insert_text $'\t'
}

_hx_mc_backward_delete() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    zle .backward-delete-char
    return 0
  fi
  local -i k n=$#_hx_ins_pos p prev_end=0
  local -a owners=()
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    p=${_hx_ins_pos[$k]}
    if (( p > prev_end )); then
      _hx_ed_from+=($(( p - 1 )))
      _hx_ed_to+=($p)
      _hx_ed_rep+=('')
      owners+=($k)
      prev_end=$p
    fi
  done
  (( $#_hx_ed_from == 0 )) && return 0
  _hx_mc_apply_and_sync delete "${owners[@]}"
}

_hx_mc_delete_char() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    zle .delete-char
    return 0
  fi
  local -i k n=$#_hx_ins_pos p len=$#BUFFER
  local -a owners=()
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    p=${_hx_ins_pos[$k]}
    if (( p < len )); then
      _hx_ed_from+=($p)
      _hx_ed_to+=($(( p + 1 )))
      _hx_ed_rep+=('')
      owners+=($k)
    fi
  done
  (( $#_hx_ed_from == 0 )) && return 0
  _hx_mc_apply_and_sync delete "${owners[@]}"
}

_hx_mc_insert_newline() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    LBUFFER+=$'\n'
    return 0
  fi
  _hx_mc_insert_text $'\n'
}

_hx_mc_backward_kill_word() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    zle .backward-kill-word
    return 0
  fi
  local -i k n=$#_hx_ins_pos p df prev_p=0
  local -a owners=()
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    p=${_hx_ins_pos[$k]}
    df=$p
    while (( df > prev_p )) && [[ ${BUFFER[$df]} == [[:blank:]] ]]; do
      (( df-- ))
    done
    if (( df > prev_p )); then
      if [[ ${BUFFER[$df]} == $'\n' ]]; then
        (( df-- ))
      elif [[ ${BUFFER[$df]} == [[:alnum:]_] ]]; then
        while (( df > prev_p )) && [[ ${BUFFER[$df]} == [[:alnum:]_] ]]; do
          (( df-- ))
        done
      else
        while (( df > prev_p )) && [[ ${BUFFER[$df]} != [[:alnum:]_[:blank:]] && ${BUFFER[$df]} != $'\n' ]]; do
          (( df-- ))
        done
      fi
    fi
    if (( df < p )); then
      _hx_ed_from+=($df)
      _hx_ed_to+=($p)
      _hx_ed_rep+=('')
      owners+=($k)
    fi
    prev_p=$p
  done
  (( $#_hx_ed_from == 0 )) && return 0
  _hx_mc_apply_and_sync delete "${owners[@]}"
}

_hx_mc_kill_to_bol() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    zle .backward-kill-line
    return 0
  fi
  local -i k n=$#_hx_ins_pos p ls df prev_p=0
  local -a owners=()
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    p=${_hx_ins_pos[$k]}
    _hx_line_start $p; ls=$REPLY
    df=$(( ls > prev_p ? ls : prev_p ))
    if (( df < p )); then
      _hx_ed_from+=($df)
      _hx_ed_to+=($p)
      _hx_ed_rep+=('')
      owners+=($k)
    fi
    prev_p=$p
  done
  (( $#_hx_ed_from == 0 )) && return 0
  _hx_mc_apply_and_sync delete "${owners[@]}"
}

_hx_mc_kill_to_eol() {
  emulate -L zsh
  if (( ! _hx_insert_mc )); then
    zle .kill-line
    return 0
  fi
  local -i k n=$#_hx_ins_pos p le dt next_p len=$#BUFFER
  local -a owners=()
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    p=${_hx_ins_pos[$k]}
    _hx_line_end $p; le=$REPLY
    next_p=$(( k < n ? _hx_ins_pos[$(( k + 1 ))] : len ))
    dt=$(( le < next_p ? le : next_p ))
    if (( dt > p )); then
      _hx_ed_from+=($p)
      _hx_ed_to+=($dt)
      _hx_ed_rep+=('')
      owners+=($k)
    fi
  done
  (( $#_hx_ed_from == 0 )) && return 0
  _hx_mc_apply_and_sync delete "${owners[@]}"
}

# Multi-cursor Insert navigation handlers (active only in hx-insert-mc).
_hx_mc_move_left() {
  emulate -L zsh
  _hx_ins_kind=point
  local -i k n=$#_hx_ins_pos
  for (( k = 1; k <= n; k++ )); do
    (( _hx_ins_pos[$k] > 0 )) && (( _hx_ins_pos[$k]-- ))
  done
  _hx_mc_dedup
}

_hx_mc_move_right() {
  emulate -L zsh
  _hx_ins_kind=point
  local -i k n=$#_hx_ins_pos len=$#BUFFER
  for (( k = 1; k <= n; k++ )); do
    (( _hx_ins_pos[$k] < len )) && (( _hx_ins_pos[$k]++ ))
  done
  _hx_mc_dedup
}

_hx_mc_move_vertical() {
  emulate -L zsh
  local -i dir=$1 k n=$#_hx_ins_pos len=$#BUFFER p ls le col tls tle line_len
  _hx_ins_kind=point
  for (( k = 1; k <= n; k++ )); do
    p=${_hx_ins_pos[$k]}
    _hx_line_start $p; ls=$REPLY
    _hx_line_end $p; le=$REPLY
    col=$(( p - ls ))
    if (( dir < 0 )); then
      (( ls == 0 )) && continue
      _hx_line_start $(( ls - 1 )); tls=$REPLY
      _hx_line_end $tls; tle=$REPLY
    else
      (( le >= len )) && continue
      tls=$(( le + 1 ))
      _hx_line_end $tls; tle=$REPLY
    fi
    line_len=$(( tle - tls ))
    if (( col > line_len )); then
      _hx_ins_pos[$k]=$tle
    else
      _hx_ins_pos[$k]=$(( tls + col ))
    fi
  done
  _hx_mc_dedup
}

_hx_mc_move_up()   { emulate -L zsh; _hx_mc_move_vertical -1; }
_hx_mc_move_down() { emulate -L zsh; _hx_mc_move_vertical 1; }

_hx_mc_move_word_left() {
  emulate -L zsh
  _hx_ins_kind=point
  local -i k n=$#_hx_ins_pos p
  for (( k = 1; k <= n; k++ )); do
    p=${_hx_ins_pos[$k]}
    while (( p > 0 )) && [[ ${BUFFER[$p]} != [[:alnum:]_] ]]; do
      (( p-- ))
    done
    while (( p > 0 )) && [[ ${BUFFER[$p]} == [[:alnum:]_] ]]; do
      (( p-- ))
    done
    _hx_ins_pos[$k]=$p
  done
  _hx_mc_dedup
}

_hx_mc_move_word_right() {
  emulate -L zsh
  _hx_ins_kind=point
  local -i k n=$#_hx_ins_pos p len=$#BUFFER
  for (( k = 1; k <= n; k++ )); do
    p=${_hx_ins_pos[$k]}
    while (( p < len )) && [[ ${BUFFER[$(( p + 1 ))]} != [[:alnum:]_] ]]; do
      (( p++ ))
    done
    while (( p < len )) && [[ ${BUFFER[$(( p + 1 ))]} == [[:alnum:]_] ]]; do
      (( p++ ))
    done
    _hx_ins_pos[$k]=$p
  done
  _hx_mc_dedup
}

_hx_mc_line_start() {
  emulate -L zsh
  _hx_ins_kind=point
  local -i k n=$#_hx_ins_pos
  for (( k = 1; k <= n; k++ )); do
    _hx_line_start ${_hx_ins_pos[$k]}
    _hx_ins_pos[$k]=$REPLY
  done
  _hx_mc_dedup
}

_hx_mc_line_end() {
  emulate -L zsh
  _hx_ins_kind=point
  local -i k n=$#_hx_ins_pos
  for (( k = 1; k <= n; k++ )); do
    _hx_line_end ${_hx_ins_pos[$k]}
    _hx_ins_pos[$k]=$REPLY
  done
  _hx_mc_dedup
}

# Apply bracketed paste payload $1 according to current mode (matches stock Helix 25.07.1).
_hx_apply_bracketed_paste() {
  emulate -L zsh
  local pasted=$1
  pasted=${pasted//$'\r\n'/$'\n'}
  pasted=${pasted//$'\r'/$'\n'}
  [[ -n $pasted ]] || return 0

  if (( _hx_insert_mc )); then
    _hx_mc_insert_text "$pasted"
    return 0
  fi

  if [[ $_hx_mode == insert ]]; then
    LBUFFER+=$pasted
    return 0
  fi

  local -i n=$#_hx_anc k f cur len=$#BUFFER plen=$#pasted
  _hx_count=0
  _hx_sticky_cols=()
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()

  if [[ $_hx_mode == select ]]; then
    local -a orig_anc=("${_hx_anc[@]}") orig_hed=("${_hx_hed[@]}") orig_cur=()
    for (( k = 1; k <= n; k++ )); do
      _hx_cursor_of ${orig_anc[$k]} ${orig_hed[$k]}
      cur=$REPLY
      (( cur > len )) && cur=$len
      orig_cur[$k]=$cur
      _hx_ed_from[$k]=$cur
      _hx_ed_to[$k]=$cur
      _hx_ed_rep[$k]=$pasted
    done
    _hx_apply_edits 1
    local -i shift_prior
    for (( k = 1; k <= n; k++ )); do
      shift_prior=$(( (k - 1) * plen ))
      if (( orig_anc[$k] < orig_cur[$k] )); then
        _hx_anc[$k]=$(( orig_anc[$k] + shift_prior ))
        _hx_hed[$k]=$(( orig_hed[$k] + shift_prior + plen ))
      else
        _hx_anc[$k]=$(( orig_anc[$k] + shift_prior + plen ))
        _hx_hed[$k]=$(( orig_hed[$k] + shift_prior + plen ))
      fi
    done
    _hx_mode=normal
    _hx_normalize
    _hx_undo_commit
    if zle 2>/dev/null; then
      zle -K hx-normal
    fi
  else
    for (( k = 1; k <= n; k++ )); do
      f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
      (( f > len )) && f=$len
      _hx_ed_from[$k]=$f
      _hx_ed_to[$k]=$f
      _hx_ed_rep[$k]=$pasted
    done
    _hx_apply_edits 1
    for (( k = 1; k <= n; k++ )); do
      _hx_anc[$k]=${_hx_ed_new_from[$k]}
      _hx_hed[$k]=${_hx_ed_new_to[$k]}
    done
    _hx_normalize
    _hx_undo_commit
  fi
  return 0
}

_hx_bracketed_paste() {
  emulate -L zsh
  local pasted=''
  zle .bracketed-paste pasted || return 0
  _hx_apply_bracketed_paste "$pasted"
}
