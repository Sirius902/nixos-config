# Helix-accurate motions, word boundaries, find/till, line selection, and goto commands.

# Character class for Helix word movement:
#   0 = newline, 1 = blank, 2 = word ([[:alnum:]_]) or non-blank (if $2==1), 3 = punctuation
_hx_char_class() {
  emulate -L zsh
  local ch=$1
  local -i long=${2:-0}
  if [[ $ch == $'\n' ]]; then
    REPLY=0
  elif [[ $ch == [[:blank:]] ]]; then
    REPLY=1
  elif (( long )) || [[ $ch == [[:alnum:]_] ]]; then
    REPLY=2
  else
    REPLY=3
  fi
}

# Move left (h) / right (l) by count.
_hx_motion_left() {
  emulate -L zsh
  local -i extend=${1:-0} count
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()

  local -i k n=$#_hx_anc cur target
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    target=$(( cur - count ))
    (( target < 0 )) && target=0
    _hx_put_cursor $k $target $extend
  done
  _hx_normalize
}

_hx_motion_right() {
  emulate -L zsh
  local -i extend=${1:-0} count len=$#BUFFER
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()

  # Accept autosuggestion at EOL in single-cursor Normal mode.
  if (( ! extend && $#_hx_anc == 1 )) && [[ $_hx_mode == normal && -n $POSTDISPLAY ]]; then
    _hx_cursor_of ${_hx_anc[1]} ${_hx_hed[1]}
    if (( len > 0 && REPLY >= len - 1 )) || (( len == 0 )); then
      _hx_undo_begin
      BUFFER+=$POSTDISPLAY
      _hx_clear_autosuggest
      _hx_reset_single $(( $#BUFFER > 0 ? $#BUFFER - 1 : 0 ))
      _hx_undo_commit
      return 0
    fi
  fi

  local -i k n=$#_hx_anc cur target
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    target=$(( cur + count ))
    (( target > len )) && target=$len
    _hx_put_cursor $k $target $extend
  done
  _hx_normalize
}

# Vertical movement (j/k) with sticky columns and optional history navigation at boundaries.
_hx_motion_vertical() {
  emulate -L zsh
  local -i dir=$1 extend=${2:-0} allow_hist=${3:-1} count len=$#BUFFER
  _hx_take_count
  count=$REPLY

  local -i n=$#_hx_anc k cur ls le col target_ls target_le target step line_len

  # Step history when on first/last line in single-cursor Normal mode.
  if (( allow_hist && ! extend && n == 1 && ZSH_HELIX_HISTORY_ON_JK )) && [[ $_hx_mode == normal ]]; then
    _hx_cursor_of ${_hx_anc[1]} ${_hx_hed[1]}
    cur=$REPLY
    _hx_line_start $cur; ls=$REPLY
    _hx_line_end $cur; le=$REPLY
    if (( dir < 0 && ls == 0 )); then
      _hx_sticky_cols=()
      if zle 2>/dev/null; then
        _hx_clear_autosuggest
        for (( step = 0; step < count; step++ )); do
          zle .up-history || break
        done
        _hx_reset_single $(( $#BUFFER > 0 ? $#BUFFER - 1 : 0 ))
        _hx_undo_clear
      fi
      return
    elif (( dir > 0 && le == len )); then
      _hx_sticky_cols=()
      if zle 2>/dev/null; then
        _hx_clear_autosuggest
        for (( step = 0; step < count; step++ )); do
          zle .down-history || break
        done
        _hx_reset_single $(( $#BUFFER > 0 ? $#BUFFER - 1 : 0 ))
        _hx_undo_clear
      fi
      return
    fi
  fi

  local -a new_sticky=()
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    _hx_line_start $cur; ls=$REPLY
    if (( ${+_hx_sticky_cols[$k]} )) && [[ -n ${_hx_sticky_cols[$k]} ]]; then
      col=${_hx_sticky_cols[$k]}
    else
      col=$(( cur - ls ))
    fi
    new_sticky[$k]=$col

    target_ls=$ls
    _hx_line_end $cur; target_le=$REPLY
    for (( step = 0; step < count; step++ )); do
      if (( dir < 0 )); then
        (( target_ls == 0 )) && break
        _hx_line_start $(( target_ls - 1 )); target_ls=$REPLY
        _hx_line_end $target_ls; target_le=$REPLY
      else
        (( target_le >= len )) && break
        target_ls=$(( target_le + 1 ))
        _hx_line_end $target_ls; target_le=$REPLY
      fi
    done

    line_len=$(( target_le - target_ls ))
    if (( line_len == 0 )); then
      target=$target_ls
    elif (( col >= line_len )); then
      target=$(( target_le - 1 ))
    else
      target=$(( target_ls + col ))
    fi
    _hx_put_cursor $k $target $extend
  done
  _hx_normalize
  if (( $#_hx_anc == $#new_sticky )); then
    _hx_sticky_cols=("${new_sticky[@]}")
  else
    _hx_sticky_cols=()
  fi
}

# Helix move_next_word_start (w / W).
_hx_motion_word_next_start() {
  emulate -L zsh
  local -i long=${1:-0} extend=${2:-0} count len=$#BUFFER
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()

  (( len == 0 )) && { _hx_normalize; return; }

  local -i k n=$#_hx_anc cur pos start end cls next_cls step a_cell
  for (( k = 1; k <= n; k++ )); do
    for (( step = 0; step < count; step++ )); do
      _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
      cur=$REPLY
      (( cur >= len )) && break

      start=$cur
      _hx_char_class "${BUFFER[$(( cur + 1 ))]}" $long; cls=$REPLY
      if (( cls == 0 || cur + 1 == len )); then
        start=$(( cur + 1 ))
      elif (( cur + 1 < len )); then
        _hx_char_class "${BUFFER[$(( cur + 2 ))]}" $long; next_cls=$REPLY
        if (( cls != next_cls )) && ! (( cls >= 2 && next_cls == 1 )); then
          start=$(( cur + 1 ))
        fi
      fi

      while (( start < len )) && [[ ${BUFFER[$(( start + 1 ))]} == $'\n' ]]; do
        (( start++ ))
      done
      if (( start >= len )); then
        _hx_put_cursor $k $len $extend
        break
      fi

      pos=$start
      _hx_char_class "${BUFFER[$(( pos + 1 ))]}" $long; cls=$REPLY
      if (( cls == 1 )); then
        while (( pos < len )); do
          _hx_char_class "${BUFFER[$(( pos + 1 ))]}" $long
          (( REPLY == 1 )) || break
          (( pos++ ))
        done
      else
        while (( pos < len )); do
          _hx_char_class "${BUFFER[$(( pos + 1 ))]}" $long
          (( REPLY == cls )) || break
          (( pos++ ))
        done
        while (( pos < len )); do
          _hx_char_class "${BUFFER[$(( pos + 1 ))]}" $long
          (( REPLY == 1 )) || break
          (( pos++ ))
        done
      fi
      end=$pos
      (( end <= start )) && end=$(( start + 1 ))
      (( end > len + 1 )) && end=$(( len + 1 ))

      if (( extend )); then
        _hx_put_cursor $k $(( end - 1 )) 1
      else
        _hx_anc[$k]=$start
        _hx_hed[$k]=$end
      fi
    done
  done
  _hx_normalize
}

# Helix move_next_word_end (e / E).
_hx_motion_word_next_end() {
  emulate -L zsh
  local -i long=${1:-0} extend=${2:-0} count len=$#BUFFER
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()

  (( len == 0 )) && { _hx_normalize; return; }

  local -i k n=$#_hx_anc cur pos start end cls next_cls step
  for (( k = 1; k <= n; k++ )); do
    for (( step = 0; step < count; step++ )); do
      _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
      cur=$REPLY
      (( cur >= len )) && break

      start=$cur
      _hx_char_class "${BUFFER[$(( cur + 1 ))]}" $long; cls=$REPLY
      if (( cls == 0 || cur + 1 == len )); then
        start=$(( cur + 1 ))
      elif (( cur + 1 < len )); then
        _hx_char_class "${BUFFER[$(( cur + 2 ))]}" $long; next_cls=$REPLY
        if (( cls != next_cls )) && ! (( cls == 1 && next_cls >= 2 )); then
          start=$(( cur + 1 ))
        fi
      fi

      while (( start < len )) && [[ ${BUFFER[$(( start + 1 ))]} == $'\n' ]]; do
        (( start++ ))
      done
      if (( start >= len )); then
        _hx_put_cursor $k $len $extend
        break
      fi

      pos=$start
      _hx_char_class "${BUFFER[$(( pos + 1 ))]}" $long; cls=$REPLY
      if (( cls == 1 )); then
        while (( pos < len )); do
          _hx_char_class "${BUFFER[$(( pos + 1 ))]}" $long
          (( REPLY == 1 )) || break
          (( pos++ ))
        done
      fi
      if (( pos < len )); then
        _hx_char_class "${BUFFER[$(( pos + 1 ))]}" $long; cls=$REPLY
        if (( cls >= 2 )); then
          while (( pos < len )); do
            _hx_char_class "${BUFFER[$(( pos + 1 ))]}" $long
            (( REPLY == cls )) || break
            (( pos++ ))
          done
        fi
      fi
      end=$pos
      (( end <= start )) && end=$(( start + 1 ))
      (( end > len + 1 )) && end=$(( len + 1 ))

      if (( extend )); then
        _hx_put_cursor $k $(( end - 1 )) 1
      else
        _hx_anc[$k]=$start
        _hx_hed[$k]=$end
      fi
    done
  done
  _hx_normalize
}

# Helix move_prev_word_start (b / B).
_hx_motion_word_prev_start() {
  emulate -L zsh
  local -i long=${1:-0} extend=${2:-0} count len=$#BUFFER
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()

  (( len == 0 )) && { _hx_normalize; return; }

  local -i k n=$#_hx_anc cur pos start_anc cls prev_cls step
  for (( k = 1; k <= n; k++ )); do
    for (( step = 0; step < count; step++ )); do
      _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
      cur=$REPLY
      (( cur == 0 )) && break

      # Determine starting offset just to the right of the backward scan.
      if (( cur == len )); then
        start_anc=$len
        pos=$(( len - 1 ))
      else
        _hx_char_class "${BUFFER[$(( cur + 1 ))]}" $long; cls=$REPLY
        _hx_char_class "${BUFFER[$cur]}" $long; prev_cls=$REPLY
        if (( cls == 0 || (cls != prev_cls && ! (cls == 1 && prev_cls >= 2)) )); then
          start_anc=$cur
          pos=$(( cur - 1 ))
        else
          start_anc=$(( cur + 1 ))
          pos=$cur
        fi
      fi

      if [[ ${BUFFER[$(( pos + 1 ))]} == $'\n' ]]; then
        while (( pos > 0 )) && [[ ${BUFFER[$(( pos + 1 ))]} == $'\n' ]]; do
          (( pos-- ))
        done
        if [[ ${BUFFER[$(( pos + 1 ))]} == $'\n' ]]; then
          _hx_put_cursor $k 0 $extend
          break
        fi
        start_anc=$(( pos + 1 ))
      fi

      _hx_char_class "${BUFFER[$(( pos + 1 ))]}" $long; cls=$REPLY
      if (( cls == 1 )); then
        while (( pos > 0 )); do
          _hx_char_class "${BUFFER[$pos]}" $long
          (( REPLY == 1 )) || break
          (( pos-- ))
        done
        if (( pos > 0 )); then
          _hx_char_class "${BUFFER[$pos]}" $long
          if (( REPLY >= 2 )); then
            (( pos-- ))
          fi
        fi
      fi
      _hx_char_class "${BUFFER[$(( pos + 1 ))]}" $long; cls=$REPLY
      if (( cls >= 2 )); then
        while (( pos > 0 )); do
          _hx_char_class "${BUFFER[$pos]}" $long
          (( REPLY == cls )) || break
          (( pos-- ))
        done
      fi

      if (( extend )); then
        _hx_put_cursor $k $pos 1
      else
        _hx_anc[$k]=$start_anc
        _hx_hed[$k]=$pos
      fi
    done
  done
  _hx_normalize
}

# Find / till character (f, t, F, T) across all selections.
_hx_motion_find_char() {
  emulate -L zsh
  local kind=$1 ch=$2
  local -i extend=${3:-0} count len=$#BUFFER
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()

  _hx_last_find_kind=$kind
  _hx_last_find_char=$ch

  (( len == 0 )) && return

  local -i k n=$#_hx_anc cur pos found step target search_from hits
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    pos=$cur
    found=-1

    case $kind in
      f|t)
        search_from=$(( cur + 1 ))
        if [[ $kind == t ]]; then
          if (( cur + 1 < len )) && [[ ${BUFFER[$(( cur + 2 ))]} == $ch ]]; then
            (( search_from++ ))
          elif (( cur + 1 == len )) && [[ $ch == $'\n' ]]; then
            (( search_from++ ))
          fi
        fi
        hits=0
        for (( pos = search_from; pos < len; pos++ )); do
          if [[ ${BUFFER[$(( pos + 1 ))]} == $ch ]]; then
            (( hits++ ))
            if (( hits == count )); then
              found=$pos
              break
            fi
          fi
        done
        if (( found < 0 && search_from <= len )) && [[ $ch == $'\n' ]]; then
          (( hits++ ))
          (( hits == count )) && found=$len
        fi
        if (( found >= 0 )); then
          if [[ $kind == t ]]; then
            target=$(( found - 1 ))
          else
            target=$found
          fi
          if (( extend )); then
            _hx_put_cursor $k $target 1
          else
            _hx_anc[$k]=$cur
            _hx_hed[$k]=$(( target + 1 ))
          fi
        fi
        ;;
      F|T)
        search_from=$(( cur - 1 ))
        if [[ $kind == T ]] && (( cur > 0 )) && [[ ${BUFFER[$cur]} == $ch ]]; then
          (( search_from-- ))
        fi
        hits=0
        for (( pos = search_from; pos >= 0; pos-- )); do
          if [[ ${BUFFER[$(( pos + 1 ))]} == $ch ]]; then
            (( hits++ ))
            if (( hits == count )); then
              found=$pos
              break
            fi
          fi
        done
        if (( found >= 0 )); then
          if [[ $kind == T ]]; then
            target=$(( found + 1 ))
          else
            target=$found
          fi
          if (( extend )); then
            _hx_put_cursor $k $target 1
          else
            _hx_anc[$k]=$(( cur < len ? cur + 1 : len ))
            _hx_hed[$k]=$target
          fi
        fi
        ;;
    esac
  done
  _hx_normalize
}

# Repeat last f/t/F/T (Alt-.); pass $1=extend.
_hx_motion_repeat_find() {
  emulate -L zsh
  [[ -n $_hx_last_find_kind ]] || return 0
  _hx_motion_find_char "$_hx_last_find_kind" "$_hx_last_find_char" ${1:-0}
}

# Select / extend full line below (x).
_hx_motion_extend_line() {
  emulate -L zsh
  local -i count len=$#BUFFER
  _hx_take_count
  count=$REPLY
  _hx_sticky_cols=()

  local -i k n=$#_hx_anc a h f t ls le step end_probe
  for (( k = 1; k <= n; k++ )); do
    a=${_hx_anc[$k]}
    h=${_hx_hed[$k]}
    f=$(( a < h ? a : h ))
    t=$(( a < h ? h : a ))
    _hx_line_start $f; ls=$REPLY
    end_probe=$(( t > f ? t - 1 : f ))
    (( end_probe > len )) && end_probe=$len
    _hx_line_end $end_probe; le=$REPLY

    # If the selection already covers the whole line(s), advance to the next line.
    if (( f == ls && t == le + 1 )); then
      if (( le < len )); then
        _hx_line_end $(( le + 1 )); le=$REPLY
      fi
    fi

    for (( step = 1; step < count; step++ )); do
      (( le >= len )) && break
      _hx_line_end $(( le + 1 )); le=$REPLY
    done

    _hx_anc[$k]=$ls
    _hx_hed[$k]=$(( le + 1 ))
  done
  _hx_normalize
}

# Extend selection to full line boundaries without advancing to the next line (X).
_hx_motion_extend_to_line_bounds() {
  emulate -L zsh
  local -i len=$#BUFFER
  _hx_count=0
  _hx_sticky_cols=()

  local -i k n=$#_hx_anc a h f t ls le end_probe
  for (( k = 1; k <= n; k++ )); do
    a=${_hx_anc[$k]}
    h=${_hx_hed[$k]}
    f=$(( a < h ? a : h ))
    t=$(( a < h ? h : a ))
    _hx_line_start $f; ls=$REPLY
    end_probe=$(( t > f ? t - 1 : f ))
    (( end_probe > len )) && end_probe=$len
    _hx_line_end $end_probe; le=$REPLY
    if (( a > h )); then
      _hx_anc[$k]=$(( le + 1 ))
      _hx_hed[$k]=$ls
    else
      _hx_anc[$k]=$ls
      _hx_hed[$k]=$(( le + 1 ))
    fi
  done
  _hx_normalize
}

# Shrink selection to exclude partial leading/trailing lines (Alt-x).
_hx_motion_shrink_to_line_bounds() {
  emulate -L zsh
  local -i len=$#BUFFER k n=$#_hx_anc a h f t ls_start ls_end le end_probe line_full_end nf nt
  _hx_count=0
  _hx_sticky_cols=()

  for (( k = 1; k <= n; k++ )); do
    a=${_hx_anc[$k]}
    h=${_hx_hed[$k]}
    f=$(( a < h ? a : h ))
    t=$(( a < h ? h : a ))
    _hx_line_start $f; ls_start=$REPLY
    if (( f > ls_start )); then
      _hx_line_end $f
      nf=$(( REPLY + 1 ))
    else
      nf=$f
    fi
    end_probe=$(( t > f ? t - 1 : f ))
    (( end_probe > len )) && end_probe=$len
    _hx_line_start $end_probe; ls_end=$REPLY
    _hx_line_end $end_probe; le=$REPLY
    line_full_end=$(( le < len ? le + 1 : le ))
    if (( t < line_full_end )); then
      nt=$ls_end
    else
      nt=$t
    fi
    if (( nf < nt )); then
      if (( a > h )); then
        _hx_anc[$k]=$nt
        _hx_hed[$k]=$nf
      else
        _hx_anc[$k]=$nf
        _hx_hed[$k]=$nt
      fi
    elif (( nf == nt && ls_start != ls_end )); then
      _hx_anc[$k]=$nf
      _hx_hed[$k]=$(( nf + 1 ))
    fi
  done
  _hx_normalize
}

# Trim leading and trailing whitespace from every selection (_).
_hx_trim_selections() {
  emulate -L zsh
  local -i len=$#BUFFER k n=$#_hx_anc a h f t tc bwd
  _hx_count=0
  _hx_sticky_cols=()

  for (( k = 1; k <= n; k++ )); do
    a=${_hx_anc[$k]}
    h=${_hx_hed[$k]}
    bwd=$(( a > h ? 1 : 0 ))
    f=$(( bwd ? h : a ))
    t=$(( bwd ? a : h ))
    tc=$(( t > len ? len : t ))
    while (( f < tc )) && [[ ${BUFFER[$(( f + 1 ))]} == [[:space:]] ]]; do
      (( f++ ))
    done
    while (( tc > f )) && [[ ${BUFFER[$tc]} == [[:space:]] ]]; do
      (( tc-- ))
    done
    if (( f < tc )); then
      if (( bwd )); then
        _hx_anc[$k]=$tc
        _hx_hed[$k]=$f
      else
        _hx_anc[$k]=$f
        _hx_hed[$k]=$tc
      fi
    else
      _hx_cursor_of $a $h
      _hx_anc[$k]=$REPLY
      _hx_hed[$k]=$(( REPLY + 1 ))
    fi
  done
  _hx_normalize
}

# Select entire buffer (%).
_hx_motion_select_all() {
  emulate -L zsh
  _hx_count=0
  _hx_sticky_cols=()
  _hx_anc=(0)
  _hx_hed=($(( $#BUFFER + 1 )))
  _hx_pri=1
  _hx_normalize
}

# Selection orientation & collapse helpers: ;, Alt-;, Alt-:.
_hx_collapse_selection() {
  emulate -L zsh
  _hx_count=0
  _hx_sticky_cols=()
  local -i k n=$#_hx_anc cur
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    _hx_anc[$k]=$cur
    _hx_hed[$k]=$(( cur + 1 ))
  done
  _hx_normalize
}

_hx_flip_selections() {
  emulate -L zsh
  _hx_count=0
  _hx_sticky_cols=()
  local -i k n=$#_hx_anc tmp
  for (( k = 1; k <= n; k++ )); do
    tmp=${_hx_anc[$k]}
    _hx_anc[$k]=${_hx_hed[$k]}
    _hx_hed[$k]=$tmp
  done
  _hx_normalize
}

_hx_ensure_forward() {
  emulate -L zsh
  _hx_count=0
  _hx_sticky_cols=()
  local -i k n=$#_hx_anc tmp
  for (( k = 1; k <= n; k++ )); do
    if (( _hx_anc[$k] > _hx_hed[$k] )); then
      tmp=${_hx_anc[$k]}
      _hx_anc[$k]=${_hx_hed[$k]}
      _hx_hed[$k]=$tmp
    fi
  done
  _hx_normalize
}

# Goto motions: gh, gl, gs, gg, ge, G, gw.
_hx_goto_line_start() {
  emulate -L zsh
  local -i extend=${1:-0} k n=$#_hx_anc cur
  _hx_count=0
  _hx_sticky_cols=()
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    _hx_line_start $cur
    _hx_put_cursor $k $REPLY $extend
  done
  _hx_normalize
}

_hx_goto_line_end() {
  emulate -L zsh
  local -i extend=${1:-0} k n=$#_hx_anc cur ls le target len=$#BUFFER
  _hx_count=0
  _hx_sticky_cols=()

  # Accept autosuggestion if already at EOL in single-cursor Normal mode.
  if (( ! extend && n == 1 )) && [[ $_hx_mode == normal && -n $POSTDISPLAY ]]; then
    _hx_cursor_of ${_hx_anc[1]} ${_hx_hed[1]}
    if (( len > 0 && REPLY >= len - 1 )) || (( len == 0 )); then
      _hx_undo_begin
      BUFFER+=$POSTDISPLAY
      _hx_clear_autosuggest
      _hx_reset_single $(( $#BUFFER > 0 ? $#BUFFER - 1 : 0 ))
      _hx_undo_commit
      return 0
    fi
  fi

  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    _hx_line_start $cur; ls=$REPLY
    _hx_line_end $cur; le=$REPLY
    target=$(( le > ls ? le - 1 : ls ))
    _hx_put_cursor $k $target $extend
  done
  _hx_normalize
}

_hx_goto_first_nonblank() {
  emulate -L zsh
  local -i extend=${1:-0} k n=$#_hx_anc cur ls le p
  _hx_count=0
  _hx_sticky_cols=()
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    _hx_line_start $cur; ls=$REPLY
    _hx_line_end $cur; le=$REPLY
    p=$ls
    while (( p < le )) && [[ ${BUFFER[$(( p + 1 ))]} == [[:blank:]] ]]; do
      (( p++ ))
    done
    (( p == le && le > ls )) && p=$(( le - 1 ))
    _hx_put_cursor $k $p $extend
  done
  _hx_normalize
}

_hx_goto_first_line() {
  emulate -L zsh
  local -i extend=${1:-0} target_line=1 len=$#BUFFER
  if (( _hx_count > 0 )); then
    target_line=$_hx_count
    _hx_count=0
  fi
  _hx_sticky_cols=()

  local -i line=1 pos=0
  while (( line < target_line && pos < len )); do
    _hx_line_end $pos
    (( REPLY >= len )) && break
    pos=$(( REPLY + 1 ))
    (( line++ ))
  done

  local -i k n=$#_hx_anc
  for (( k = 1; k <= n; k++ )); do
    _hx_put_cursor $k $pos $extend
  done
  _hx_normalize
}

_hx_goto_last_line() {
  emulate -L zsh
  local -i extend=${1:-0} len=$#BUFFER ls
  _hx_count=0
  _hx_sticky_cols=()
  _hx_line_start $len; ls=$REPLY

  local -i k n=$#_hx_anc
  for (( k = 1; k <= n; k++ )); do
    _hx_put_cursor $k $ls $extend
  done
  _hx_normalize
}

# Goto line by numeric count (<count>G); no-op without count (stock Helix).
_hx_goto_line() {
  emulate -L zsh
  local -i extend=${1:-0}
  if (( _hx_count > 0 )); then
    _hx_goto_first_line $extend
  fi
  return 0
}

# Scan BUFFER for 2+-char [[:alnum:]_] words (excluding the word under the primary cursor),
# rank by proximity to primary cursor (ties prefer forward), and assign 2-char jump labels.
_hx_gw_prepare() {
  emulate -L zsh
  _hx_gw_starts=()
  _hx_gw_ends=()
  _hx_gw_labels=()

  local raw_alpha=${ZSH_HELIX_JUMP_LABEL_ALPHABET:-abcdefghijklmnopqrstuvwxyz}
  local alpha='' ch
  local -i i n_raw=$#raw_alpha
  for (( i = 1; i <= n_raw; i++ )); do
    ch=${raw_alpha[$i]}
    [[ $alpha == *"$ch"* ]] || alpha+=$ch
  done
  [[ -z $alpha ]] && alpha='abcdefghijklmnopqrstuvwxyz'
  local -i n_alpha=$#alpha

  local -i len=$#BUFFER p=0 w_start w_end pri_cur
  _hx_cursor_of ${_hx_anc[$_hx_pri]} ${_hx_hed[$_hx_pri]}
  pri_cur=$REPLY

  while (( p < len )); do
    if [[ ${BUFFER[$(( p + 1 ))]} == [[:alnum:]_] ]]; then
      w_start=$p
      (( p++ ))
      while (( p < len )) && [[ ${BUFFER[$(( p + 1 ))]} == [[:alnum:]_] ]]; do
        (( p++ ))
      done
      w_end=$p
      if (( w_end - w_start >= 2 )) && ! (( w_start <= pri_cur && pri_cur < w_end )); then
        _hx_gw_starts+=($w_start)
        _hx_gw_ends+=($w_end)
      fi
    else
      (( p++ ))
    fi
  done

  local -i m=$#_hx_gw_starts
  (( m == 0 )) && return 1

  local -a order=()
  local -i j key key_s key_d key_b cur_i cur_s cur_d cur_b
  for (( i = 1; i <= m; i++ )); do
    order[$i]=$i
    _hx_gw_labels[$i]=''
  done

  for (( i = 2; i <= m; i++ )); do
    key=${order[$i]}
    key_s=${_hx_gw_starts[$key]}
    key_d=$(( key_s >= pri_cur ? key_s - pri_cur : pri_cur - key_s ))
    key_b=$(( key_s < pri_cur ? 1 : 0 ))
    j=$(( i - 1 ))
    while (( j >= 1 )); do
      cur_i=${order[$j]}
      cur_s=${_hx_gw_starts[$cur_i]}
      cur_d=$(( cur_s >= pri_cur ? cur_s - pri_cur : pri_cur - cur_s ))
      cur_b=$(( cur_s < pri_cur ? 1 : 0 ))
      if (( cur_d > key_d || (cur_d == key_d && cur_b > key_b) )); then
        order[$(( j + 1 ))]=$cur_i
        (( j-- ))
      else
        break
      fi
    done
    order[$(( j + 1 ))]=$key
  done

  local -i max_labels=$(( n_alpha * n_alpha ))
  local -i limit=$(( m < max_labels ? m : max_labels ))
  local -i r idx i1 i2
  for (( r = 0; r < limit; r++ )); do
    idx=${order[$(( r + 1 ))]}
    i1=$(( r / n_alpha + 1 ))
    i2=$(( r % n_alpha + 1 ))
    _hx_gw_labels[$idx]="${alpha[$i1]}${alpha[$i2]}"
  done
  return 0
}

# Build length-preserving overlaid buffer and highlight spans for gw labels.
_hx_gw_build_overlay() {
  emulate -L zsh
  local orig_buf=$1 label_style=$2
  local -i len=$#orig_buf m=$#_hx_gw_starts i pos=0 s
  local out='' lbl
  _hx_gw_overlay_hl=()

  for (( i = 1; i <= m; i++ )); do
    lbl=${_hx_gw_labels[$i]}
    [[ -n $lbl ]] || continue
    s=${_hx_gw_starts[$i]}
    (( s > pos )) && out+=${orig_buf[$(( pos + 1 )),$s]}
    out+=$lbl
    pos=$(( s + 2 ))
    [[ -n $label_style ]] && _hx_gw_overlay_hl+=("$s $(( s + 2 )) ${label_style} memo=zsh-helix")
  done
  (( pos < len )) && out+=${orig_buf[$(( pos + 1 )),$len]}
  _hx_gw_overlay_buf=$out
}

_hx_gw_has_prefix() {
  emulate -L zsh
  local c1=$1 lbl
  local -i i m=$#_hx_gw_labels
  for (( i = 1; i <= m; i++ )); do
    lbl=${_hx_gw_labels[$i]}
    [[ -n $lbl && ${lbl[1]} == "$c1" ]] && return 0
  done
  return 1
}

_hx_gw_lookup() {
  emulate -L zsh
  local target=$1
  local -i i m=$#_hx_gw_labels
  for (( i = 1; i <= m; i++ )); do
    if [[ ${_hx_gw_labels[$i]} == "$target" ]]; then
      REPLY=$i
      return 0
    fi
  done
  return 1
}

# Apply a resolved gw target word [w_start, w_end): Normal selects the whole word,
# Select extends primary anchor to word end (forward) or word start (backward).
_hx_gw_apply_jump() {
  emulate -L zsh
  local -i w_start=$1 w_end=$2 extend=${3:-0} a_cell
  _hx_count=0
  _hx_sticky_cols=()
  if (( extend )); then
    _hx_anchor_cell_of ${_hx_anc[$_hx_pri]} ${_hx_hed[$_hx_pri]}
    a_cell=$REPLY
    if (( w_start >= a_cell )); then
      _hx_anc=($a_cell)
      _hx_hed=($w_end)
    else
      _hx_anc=($(( a_cell + 1 )))
      _hx_hed=($w_start)
    fi
  else
    _hx_anc=($w_start)
    _hx_hed=($w_end)
  fi
  _hx_pri=1
  _hx_normalize
}

# Interactive goto_word (gw) overlay in Normal and Select modes.
_hx_goto_word() {
  emulate -L zsh
  local -i extend=${1:-0}
  _hx_count=0
  _hx_gw_prepare || return 0

  local label_style=${ZSH_HELIX_STYLE_JUMP_LABEL:-bold,standout}
  local orig_buf=$BUFFER
  local -i orig_cursor=$CURSOR matched=0 target_start=0 target_end=0
  local -a base_hl=("${region_highlight[@]}")

  _hx_gw_build_overlay "$orig_buf" "$label_style"

  # Shadow BUFFER/region_highlight locally so zle -R renders labels in-place
  # without mutating undo history or re-triggering syntax highlighting.
  () {
    local +h BUFFER=$_hx_gw_overlay_buf
    local +h CURSOR=$orig_cursor
    local +h POSTDISPLAY=''
    local +h -a region_highlight=("${base_hl[@]}" "${_hx_gw_overlay_hl[@]}")
    zle -R

    local c1='' c2=''
    read -k 1 -r c1 || return 1
    [[ $c1 == $'\e' || $c1 == $'\C-c' || $c1 == $'\C-g' ]] && return 1
    _hx_gw_has_prefix "$c1" || return 1

    read -k 1 -r c2 || return 1
    [[ $c2 == $'\e' || $c2 == $'\C-c' || $c2 == $'\C-g' ]] && return 1

    if _hx_gw_lookup "${c1}${c2}"; then
      target_start=${_hx_gw_starts[$REPLY]}
      target_end=${_hx_gw_ends[$REPLY]}
      matched=1
    fi
  }

  if (( matched )); then
    _hx_gw_apply_jump $target_start $target_end $extend
  else
    CURSOR=$orig_cursor
  fi
}
