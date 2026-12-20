# Bracket matching (mm), text objects (mi/ma), and surround operations (ms/md/mr).

# Map any delimiter char to its (open, close) pair in reply=(open close).
_hx_pair_chars() {
  emulate -L zsh
  case $1 in
    '('|')') reply=('(' ')') ;;
    '['|']') reply=('[' ']') ;;
    '{'|'}') reply=('{' '}') ;;
    '<'|'>') reply=('<' '>') ;;
    *)       reply=("$1" "$1") ;;
  esac
}

# Find enclosing symmetric quote pair for char $2 around 0-based offset $1.
# Sets reply=(open_idx close_idx) and returns 0 on match, 1 if not found.
_hx_find_quote_pair() {
  emulate -L zsh
  local -i cur=$1 len=$#BUFFER
  local q=$2
  local -i ls le i escaped=0
  _hx_line_start $cur; ls=$REPLY
  _hx_line_end $cur; le=$REPLY

  local -a qs=()
  local ch
  for (( i = ls; i < le; i++ )); do
    ch=${BUFFER[$(( i + 1 ))]}
    if (( escaped )); then
      escaped=0
      continue
    fi
    if [[ $ch == '\' && $q != '\' ]]; then
      escaped=1
      continue
    fi
    [[ $ch == $q ]] && qs+=($i)
  done

  local -i m=$#qs p1 p2
  (( m < 2 )) && return 1

  # Prefer pair enclosing cur; fall back to next pair on the same line.
  for (( i = 1; i + 1 <= m; i += 2 )); do
    p1=${qs[$i]}
    p2=${qs[$(( i + 1 ))]}
    if (( cur >= p1 && cur <= p2 )); then
      reply=($p1 $p2)
      return 0
    fi
  done
  for (( i = 1; i + 1 <= m; i += 2 )); do
    p1=${qs[$i]}
    p2=${qs[$(( i + 1 ))]}
    if (( p1 > cur )); then
      reply=($p1 $p2)
      return 0
    fi
  done
  return 1
}

# Find enclosing asymmetric pair ($2=open, $3=close) around 0-based offset $1.
# Sets reply=(open_idx close_idx) and returns 0 on match, 1 if not found.
_hx_find_bracket_pair() {
  emulate -L zsh
  local -i cur=$1 len=$#BUFFER
  local op=$2 cl=$3
  (( len == 0 )) && return 1
  (( cur >= len )) && cur=$(( len - 1 ))

  local -i open_idx=-1 close_idx=-1 depth=0 i
  local ch=${BUFFER[$(( cur + 1 ))]}

  if [[ $ch == $op ]]; then
    open_idx=$cur
    depth=1
    for (( i = cur + 1; i < len; i++ )); do
      ch=${BUFFER[$(( i + 1 ))]}
      if [[ $ch == $op ]]; then
        (( depth++ ))
      elif [[ $ch == $cl ]]; then
        (( depth-- ))
        if (( depth == 0 )); then
          close_idx=$i
          break
        fi
      fi
    done
  elif [[ $ch == $cl ]]; then
    close_idx=$cur
    depth=1
    for (( i = cur - 1; i >= 0; i-- )); do
      ch=${BUFFER[$(( i + 1 ))]}
      if [[ $ch == $cl ]]; then
        (( depth++ ))
      elif [[ $ch == $op ]]; then
        (( depth-- ))
        if (( depth == 0 )); then
          open_idx=$i
          break
        fi
      fi
    done
  else
    # Scan backward for nearest unmatched opener.
    depth=0
    for (( i = cur; i >= 0; i-- )); do
      ch=${BUFFER[$(( i + 1 ))]}
      if [[ $ch == $cl ]]; then
        (( depth++ ))
      elif [[ $ch == $op ]]; then
        if (( depth == 0 )); then
          open_idx=$i
          break
        fi
        (( depth-- ))
      fi
    done
    if (( open_idx >= 0 )); then
      depth=1
      for (( i = open_idx + 1; i < len; i++ )); do
        ch=${BUFFER[$(( i + 1 ))]}
        if [[ $ch == $op ]]; then
          (( depth++ ))
        elif [[ $ch == $cl ]]; then
          (( depth-- ))
          if (( depth == 0 )); then
            close_idx=$i
            break
          fi
        fi
      done
    fi
  fi

  if (( open_idx >= 0 && close_idx > open_idx )); then
    reply=($open_idx $close_idx)
    return 0
  fi
  return 1
}

# Find enclosing pair for any char $2 around offset $1 -> reply=(open_idx close_idx).
_hx_find_enclosing_pair() {
  emulate -L zsh
  local -i cur=$1
  local ch=$2
  _hx_pair_chars "$ch"
  local op=${reply[1]} cl=${reply[2]}
  if [[ $op == $cl ]]; then
    _hx_find_quote_pair $cur "$op"
  else
    _hx_find_bracket_pair $cur "$op" "$cl"
  fi
}

# Match bracket (mm): jump to matching bracket across all selections.
_hx_match_bracket() {
  emulate -L zsh
  local -i extend=${1:-0} len=$#BUFFER
  _hx_count=0
  _hx_sticky_cols=()
  (( len == 0 )) && return

  local -i k n=$#_hx_anc cur target i found_pos
  local ch
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    (( cur >= len )) && cur=$(( len - 1 ))
    ch=${BUFFER[$(( cur + 1 ))]}
    target=-1

    case $ch in
      '('|')'|'['|']'|'{'|'}'|'<'|'>')
        if _hx_find_enclosing_pair $cur "$ch"; then
          if (( cur == reply[1] )); then
            target=${reply[2]}
          else
            target=${reply[1]}
          fi
        fi
        ;;
      *)
        # Scan forward for next bracket and jump to its match, or enclosing bracket.
        found_pos=-1
        for (( i = cur; i < len; i++ )); do
          case ${BUFFER[$(( i + 1 ))]} in
            '('|')'|'['|']'|'{'|'}')
              found_pos=$i
              break
              ;;
          esac
        done
        if (( found_pos >= 0 )) && _hx_find_enclosing_pair $found_pos "${BUFFER[$(( found_pos + 1 ))]}"; then
          if (( found_pos == reply[1] )); then
            target=${reply[2]}
          else
            target=${reply[1]}
          fi
        fi
        ;;
    esac

    if (( target >= 0 )); then
      _hx_put_cursor $k $target $extend
    fi
  done
  _hx_normalize
}

# Select text object: $1 = inner|around, $2 = obj char (w, W, (), [], {}, <>, ", ', `).
_hx_select_textobject() {
  emulate -L zsh
  local kind=$1 obj=$2
  local -i len=$#BUFFER
  _hx_count=0
  _hx_sticky_cols=()
  (( len == 0 )) && return

  local -i k n=$#_hx_anc cur f t cls long wcls orig_t p_open p_close
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    (( cur >= len )) && cur=$(( len - 1 ))

    case $obj in
      w|W)
        long=0
        [[ $obj == W ]] && long=1
        _hx_char_class "${BUFFER[$(( cur + 1 ))]}" $long; cls=$REPLY
        f=$cur
        t=$(( cur + 1 ))
        while (( f > 0 )); do
          _hx_char_class "${BUFFER[$f]}" $long
          (( REPLY == cls )) || break
          (( f-- ))
        done
        while (( t < len )); do
          _hx_char_class "${BUFFER[$(( t + 1 ))]}" $long
          (( REPLY == cls )) || break
          (( t++ ))
        done
        if [[ $kind == around ]]; then
          if (( cls == 1 )); then
            # On whitespace: include following word if any.
            if (( t < len )); then
              _hx_char_class "${BUFFER[$(( t + 1 ))]}" $long
              wcls=$REPLY
              if (( wcls >= 2 )); then
                while (( t < len )); do
                  _hx_char_class "${BUFFER[$(( t + 1 ))]}" $long
                  (( REPLY == wcls )) || break
                  (( t++ ))
                done
              fi
            fi
          else
            # Prefer trailing blanks; otherwise leading blanks.
            orig_t=$t
            while (( t < len )) && [[ ${BUFFER[$(( t + 1 ))]} == [[:blank:]] ]]; do
              (( t++ ))
            done
            if (( t == orig_t )); then
              while (( f > 0 )) && [[ ${BUFFER[$f]} == [[:blank:]] ]]; do
                (( f-- ))
              done
            fi
          fi
        fi
        _hx_anc[$k]=$f
        _hx_hed[$k]=$t
        ;;
      *)
        if _hx_find_enclosing_pair $cur "$obj"; then
          p_open=${reply[1]}
          p_close=${reply[2]}
          if [[ $kind == inner ]]; then
            if (( p_open + 1 < p_close )); then
              _hx_anc[$k]=$(( p_open + 1 ))
              _hx_hed[$k]=$p_close
            fi
          else
            _hx_anc[$k]=$p_open
            _hx_hed[$k]=$(( p_close + 1 ))
          fi
        fi
        ;;
    esac
  done
  _hx_normalize
}

# Surround add (ms<ch>): wrap every selection with delimiter pair.
_hx_surround_add() {
  emulate -L zsh
  local ch=$1
  _hx_count=0
  _hx_sticky_cols=()
  _hx_pair_chars "$ch"
  local op=${reply[1]} cl=${reply[2]}

  local -i n=$#_hx_anc k f t len=$#BUFFER
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= n; k++ )); do
    f=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_anc[$k] : _hx_hed[$k] ))
    t=$(( _hx_anc[$k] < _hx_hed[$k] ? _hx_hed[$k] : _hx_anc[$k] ))
    (( t > len )) && t=$len
    _hx_slice $f $t
    _hx_ed_from[$k]=$f
    _hx_ed_to[$k]=$t
    _hx_ed_rep[$k]="${op}${REPLY}${cl}"
  done

  _hx_apply_edits 1
  for (( k = 1; k <= n; k++ )); do
    if (( _hx_anc[$k] > _hx_hed[$k] )); then
      _hx_anc[$k]=${_hx_ed_new_to[$k]}
      _hx_hed[$k]=${_hx_ed_new_from[$k]}
    else
      _hx_anc[$k]=${_hx_ed_new_from[$k]}
      _hx_hed[$k]=${_hx_ed_new_to[$k]}
    fi
  done
  _hx_normalize
  _hx_undo_save
}

# Surround delete (md<ch>) and surround replace (mr<from><to>).
_hx_surround_modify() {
  emulate -L zsh
  local src=$1 dst_open=$2 dst_close=$3
  local -i len=$#BUFFER
  _hx_count=0
  _hx_sticky_cols=()
  (( len == 0 )) && return

  # Collect unique delimiter edit points across all selections.
  local -A edits_map=()
  local -i k n=$#_hx_anc cur p_open p_close
  for (( k = 1; k <= n; k++ )); do
    _hx_cursor_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    cur=$REPLY
    if _hx_find_enclosing_pair $cur "$src"; then
      p_open=${reply[1]}
      p_close=${reply[2]}
      edits_map[$p_open]=$dst_open
      edits_map[$p_close]=$dst_close
    fi
  done

  (( $#edits_map == 0 )) && return

  # Sort edit positions ascending.
  local -a positions=(${(on)${(k)edits_map}})
  local -i m=$#positions pos
  _hx_ed_from=()
  _hx_ed_to=()
  _hx_ed_rep=()
  for (( k = 1; k <= m; k++ )); do
    pos=${positions[$k]}
    _hx_ed_from[$k]=$pos
    _hx_ed_to[$k]=$(( pos + 1 ))
    _hx_ed_rep[$k]=${edits_map[$pos]}
  done

  # Track offset shifts for existing selections when deleting delimiters.
  local -a orig_anc=("${_hx_anc[@]}") orig_hed=("${_hx_hed[@]}")
  _hx_apply_edits 1

  local -i j shift_a shift_h d
  for (( k = 1; k <= n; k++ )); do
    shift_a=0
    shift_h=0
    for (( j = 1; j <= m; j++ )); do
      pos=${positions[$j]}
      d=$(( ${#_hx_ed_rep[$j]} - 1 ))
      (( pos < orig_anc[$k] )) && (( shift_a += d ))
      (( pos < orig_hed[$k] )) && (( shift_h += d ))
    done
    _hx_anc[$k]=$(( orig_anc[$k] + shift_a ))
    _hx_hed[$k]=$(( orig_hed[$k] + shift_h ))
  done
  _hx_normalize
  _hx_undo_save
}

_hx_surround_delete() {
  emulate -L zsh
  _hx_surround_modify "$1" '' ''
}

_hx_surround_replace() {
  emulate -L zsh
  _hx_pair_chars "$2"
  _hx_surround_modify "$1" "${reply[1]}" "${reply[2]}"
}
