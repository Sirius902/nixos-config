# Core selection state, coordinate helpers, atomic multi-cursor edits, and undo snapshots.

typeset -ga _hx_anc=(0)
typeset -ga _hx_hed=(1)
typeset -gi _hx_pri=1
typeset -g  _hx_mode=insert
typeset -g  _hx_prefix_return=hx-normal
typeset -gi _hx_count=0

typeset -ga _hx_yank=()
typeset -g  _hx_last_find_kind=''
typeset -g  _hx_last_find_char=''
typeset -ga _hx_sticky_cols=()

typeset -ga _hx_u_pre_buf=()  _hx_u_pre_anc=()  _hx_u_pre_hed=()  _hx_u_pre_pri=()
typeset -ga _hx_u_post_buf=() _hx_u_post_anc=() _hx_u_post_hed=() _hx_u_post_pri=()
typeset -ga _hx_r_pre_buf=()  _hx_r_pre_anc=()  _hx_r_pre_hed=()  _hx_r_pre_pri=()
typeset -ga _hx_r_post_buf=() _hx_r_post_anc=() _hx_r_post_hed=() _hx_r_post_pri=()

typeset -gi _hx_tx_active=0
typeset -g  _hx_tx_buf=''
typeset -g  _hx_tx_anc=''
typeset -g  _hx_tx_hed=''
typeset -gi _hx_tx_pri=1

typeset -gi _hx_insert_mc=0
typeset -ga _hx_ins_pos=()
typeset -g  _hx_ins_kind=point
typeset -ga _hx_ins_span=()
typeset -ga _hx_ins_anc=()
typeset -g  _hx_ins_orig_left=''
typeset -g  _hx_ins_orig_right=''
typeset -gi _hx_ins_orig_f=0
typeset -gi _hx_ins_orig_span=1
typeset -gi _hx_ins_prev_len=0
typeset -gi _hx_ins_prev_cur=0

typeset -g  _hx_last_regex=''

typeset -ga _hx_ed_from=()
typeset -ga _hx_ed_to=()
typeset -ga _hx_ed_rep=()
typeset -ga _hx_ed_new_from=()
typeset -ga _hx_ed_new_to=()

typeset -gi _hx_hooks_anchored=0
typeset -g  _hx_last_cursor_seq=''
typeset -g  _hx_last_pure_mode=''
typeset -g  _hx_clipboard_copy=''
typeset -g  _hx_clipboard_paste=''
typeset -gi _hx_clipboard_probed=0

# Minibuffer live-preview state (active only while inside s / S / K / Alt-K recursive-edit).
typeset -g  _hx_mb_mode=''
typeset -g  _hx_mb_orig_buf=''
typeset -gi _hx_mb_p_off=0
typeset -gi _hx_mb_prompt_start=0
typeset -gi _hx_mb_prompt_end=0
typeset -ga _hx_mb_base_hl=()
typeset -ga _hx_match_anc=()
typeset -ga _hx_match_hed=()
typeset -gi _hx_match_pri=1

# Jump-label (gw) working state shared between pure helpers and _hx_goto_word.
typeset -ga _hx_gw_starts=()
typeset -ga _hx_gw_ends=()
typeset -ga _hx_gw_labels=()
typeset -g  _hx_gw_overlay_buf=''
typeset -ga _hx_gw_overlay_hl=()

# Return the effective numeric count (defaults to 1) and reset accumulator.
_hx_take_count() {
  emulate -L zsh
  if (( _hx_count > 0 )); then
    REPLY=$_hx_count
    _hx_count=0
  else
    REPLY=1
  fi
}

# Reset selections to a single 1-char cursor at 0-based offset $1 (defaults to $CURSOR).
_hx_reset_single() {
  emulate -L zsh
  local -i len=$#BUFFER
  local -i p=${1:-$CURSOR}
  (( p < 0 )) && p=0
  (( p > len )) && p=$len
  _hx_anc=($p)
  _hx_hed=($(( p + 1 )))
  _hx_pri=1
  _hx_sticky_cols=()
  _hx_count=0
  CURSOR=$p
  REGION_ACTIVE=0
  if zle 2>/dev/null && (( ! ZLE_RECURSIVE )) && [[ $_hx_mode != insert ]] && (( $+functions[_hx_sync_highlights] )); then
    _hx_sync_highlights
  fi
  return 0
}

# Compute 0-based cursor cell from half-open (anc, hed) into REPLY.
_hx_cursor_of() {
  emulate -L zsh
  local -i anc=$1 hed=$2 len=$#BUFFER
  if (( anc < hed )); then
    REPLY=$(( hed - 1 ))
  else
    REPLY=$hed
  fi
  (( REPLY < 0 )) && REPLY=0
  (( REPLY > len )) && REPLY=$len
}

# Compute inclusive 0-based anchor cell from half-open (anc, hed) into REPLY.
_hx_anchor_cell_of() {
  emulate -L zsh
  local -i anc=$1 hed=$2
  if (( anc < hed )); then
    REPLY=$anc
  else
    REPLY=$(( anc - 1 ))
  fi
}

# Return the buffer slice for half-open 0-based [from, to) in REPLY.
_hx_slice() {
  emulate -L zsh
  local -i f=$1 t=$2 len=$#BUFFER
  (( f < 0 )) && f=0
  (( t > len )) && t=$len
  if (( f >= t )); then
    REPLY=''
  else
    REPLY=${BUFFER[$(( f + 1 )),$t]}
  fi
}

# Line start (0-based) containing offset $1 -> REPLY.
_hx_line_start() {
  emulate -L zsh
  local -i p=$1 len=$#BUFFER
  (( p < 0 )) && p=0
  (( p > len )) && p=$len
  if (( p == 0 )); then
    REPLY=0
    return
  fi
  local before=${BUFFER[1,$p]}
  if [[ $before == *$'\n'* ]]; then
    before=${before%$'\n'*}
    REPLY=$(( $#before + 1 ))
  else
    REPLY=0
  fi
}

# Line end (0-based offset of '\n', or $#BUFFER on the last line) containing offset $1 -> REPLY.
_hx_line_end() {
  emulate -L zsh
  local -i p=$1 len=$#BUFFER
  (( p < 0 )) && p=0
  (( p > len )) && p=$len
  if (( p >= len )); then
    REPLY=$len
    return
  fi
  local after=${BUFFER[$(( p + 1 )),-1]}
  if [[ $after == *$'\n'* ]]; then
    after=${after%%$'\n'*}
    REPLY=$(( p + $#after ))
  else
    REPLY=$len
  fi
}

# Move selection k's cursor to target 0-based cell $2, extending if $3 == 1.
# Writes updated (anc, hed) directly into _hx_anc[$1] and _hx_hed[$1].
_hx_put_cursor() {
  emulate -L zsh
  local -i k=$1 target=$2 extend=$3 len=$#BUFFER
  (( target < 0 )) && target=0
  (( target > len )) && target=$len
  if (( extend )); then
    local -i a_cell
    _hx_anchor_cell_of ${_hx_anc[$k]} ${_hx_hed[$k]}
    a_cell=$REPLY
    if (( target >= a_cell )); then
      _hx_anc[$k]=$a_cell
      _hx_hed[$k]=$(( target + 1 ))
    else
      _hx_anc[$k]=$(( a_cell + 1 ))
      _hx_hed[$k]=$target
    fi
  else
    _hx_anc[$k]=$target
    _hx_hed[$k]=$(( target + 1 ))
  fi
}

# Clamp, sort ascending by start offset, merge overlapping selections, and sync CURSOR.
_hx_normalize() {
  emulate -L zsh
  local -i len=$#BUFFER max_off=$(( $#BUFFER + 1 ))
  local -i n=$#_hx_anc

  if (( n == 0 )); then
    _hx_anc=(0)
    _hx_hed=(1)
    _hx_pri=1
    CURSOR=0
    REGION_ACTIVE=0
    return
  fi

  (( _hx_pri < 1 || _hx_pri > n )) && _hx_pri=1

  local -i i j a h f t
  for (( i = 1; i <= n; i++ )); do
    a=${_hx_anc[$i]}
    h=${_hx_hed[$i]}
    (( a < 0 )) && a=0
    (( h < 0 )) && h=0
    (( a > max_off )) && a=$max_off
    (( h > max_off )) && h=$max_off
    if (( a == h )); then
      if (( a <= len )); then
        h=$(( a + 1 ))
      else
        a=$len
        h=$max_off
      fi
    fi
    f=$(( a < h ? a : h ))
    t=$(( a < h ? h : a ))
    if (( f > len )); then
      a=$len
      h=$max_off
    elif (( t - f == 1 && a > h )); then
      a=$f
      h=$t
    fi
    _hx_anc[$i]=$a
    _hx_hed[$i]=$h
  done

  # Insertion sort ascending by from (tie-break by to), preserving _hx_pri.
  if (( n > 1 )); then
    local -i key_a key_h key_f key_t cur_f cur_t key_is_pri
    for (( i = 2; i <= n; i++ )); do
      key_a=${_hx_anc[$i]}
      key_h=${_hx_hed[$i]}
      key_f=$(( key_a < key_h ? key_a : key_h ))
      key_t=$(( key_a < key_h ? key_h : key_a ))
      key_is_pri=$(( i == _hx_pri ? 1 : 0 ))
      j=$(( i - 1 ))
      while (( j >= 1 )); do
        cur_f=$(( _hx_anc[$j] < _hx_hed[$j] ? _hx_anc[$j] : _hx_hed[$j] ))
        cur_t=$(( _hx_anc[$j] < _hx_hed[$j] ? _hx_hed[$j] : _hx_anc[$j] ))
        if (( cur_f > key_f || (cur_f == key_f && cur_t > key_t) )); then
          _hx_anc[$(( j + 1 ))]=${_hx_anc[$j]}
          _hx_hed[$(( j + 1 ))]=${_hx_hed[$j]}
          (( j == _hx_pri )) && _hx_pri=$(( j + 1 ))
          (( j-- ))
        else
          break
        fi
      done
      _hx_anc[$(( j + 1 ))]=$key_a
      _hx_hed[$(( j + 1 ))]=$key_h
      (( key_is_pri )) && _hx_pri=$(( j + 1 ))
    done

    # Merge strictly overlapping half-open ranges (next.from < cur.to).
    local -a m_anc m_hed
    local -i m_n=1 new_pri=1
    m_anc=(${_hx_anc[1]})
    m_hed=(${_hx_hed[1]})
    local -i cur_a cur_h nxt_a nxt_h cf ct nf nt merged_to
    for (( i = 2; i <= n; i++ )); do
      cur_a=${m_anc[$m_n]}
      cur_h=${m_hed[$m_n]}
      cf=$(( cur_a < cur_h ? cur_a : cur_h ))
      ct=$(( cur_a < cur_h ? cur_h : cur_a ))

      nxt_a=${_hx_anc[$i]}
      nxt_h=${_hx_hed[$i]}
      nf=$(( nxt_a < nxt_h ? nxt_a : nxt_h ))
      nt=$(( nxt_a < nxt_h ? nxt_h : nxt_a ))

      if (( nf < ct )); then
        merged_to=$(( ct > nt ? ct : nt ))
        if (( i == _hx_pri )); then
          new_pri=$m_n
          if (( nxt_a > nxt_h )); then
            m_anc[$m_n]=$merged_to
            m_hed[$m_n]=$cf
          else
            m_anc[$m_n]=$cf
            m_hed[$m_n]=$merged_to
          fi
        else
          if (( cur_a > cur_h )); then
            m_anc[$m_n]=$merged_to
            m_hed[$m_n]=$cf
          else
            m_anc[$m_n]=$cf
            m_hed[$m_n]=$merged_to
          fi
        fi
      else
        (( m_n++ ))
        m_anc[$m_n]=$nxt_a
        m_hed[$m_n]=$nxt_h
        (( i == _hx_pri )) && new_pri=$m_n
      fi
    done
    _hx_anc=("${m_anc[@]}")
    _hx_hed=("${m_hed[@]}")
    _hx_pri=$new_pri
  fi

  _hx_cursor_of ${_hx_anc[$_hx_pri]} ${_hx_hed[$_hx_pri]}
  CURSOR=$REPLY
  REGION_ACTIVE=0
  if zle 2>/dev/null && (( ! ZLE_RECURSIVE )) && [[ $_hx_mode != insert ]] && (( $+functions[_hx_sync_highlights] )); then
    _hx_sync_highlights
  fi
  return 0
}

# Begin an undo transaction capturing pre-edit buffer and selections.
# Zsh's UNDO_CHANGE_NO never changes on zle .undo/.redo, so zsh-helix tracks
# its own bounded pre/post undo stack.
_hx_undo_begin() {
  emulate -L zsh
  _hx_tx_active=1
  _hx_tx_buf=$BUFFER
  _hx_tx_anc="${(j: :)_hx_anc}"
  _hx_tx_hed="${(j: :)_hx_hed}"
  _hx_tx_pri=$_hx_pri
  if zle 2>/dev/null && (( ! ZLE_RECURSIVE )); then
    zle .split-undo
  fi
  return 0
}

# Commit the active undo transaction if BUFFER actually changed.
_hx_undo_commit() {
  emulate -L zsh
  (( _hx_tx_active )) || return 0
  _hx_tx_active=0
  [[ $BUFFER == $_hx_tx_buf ]] && return 0

  _hx_r_pre_buf=();  _hx_r_pre_anc=();  _hx_r_pre_hed=();  _hx_r_pre_pri=()
  _hx_r_post_buf=(); _hx_r_post_anc=(); _hx_r_post_hed=(); _hx_r_post_pri=()

  _hx_u_pre_buf+=("$_hx_tx_buf")
  _hx_u_pre_anc+=("$_hx_tx_anc")
  _hx_u_pre_hed+=("$_hx_tx_hed")
  _hx_u_pre_pri+=($_hx_tx_pri)
  _hx_u_post_buf+=("$BUFFER")
  _hx_u_post_anc+=("${(j: :)_hx_anc}")
  _hx_u_post_hed+=("${(j: :)_hx_hed}")
  _hx_u_post_pri+=($_hx_pri)

  if (( $#_hx_u_pre_buf > 200 )); then
    shift _hx_u_pre_buf  _hx_u_pre_anc  _hx_u_pre_hed  _hx_u_pre_pri
    shift _hx_u_post_buf _hx_u_post_anc _hx_u_post_hed _hx_u_post_pri
  fi
  return 0
}

# Clear undo/redo history and any open transaction (called on new prompt / history nav).
_hx_undo_clear() {
  emulate -L zsh
  _hx_u_pre_buf=();  _hx_u_pre_anc=();  _hx_u_pre_hed=();  _hx_u_pre_pri=()
  _hx_u_post_buf=(); _hx_u_post_anc=(); _hx_u_post_hed=(); _hx_u_post_pri=()
  _hx_r_pre_buf=();  _hx_r_pre_anc=();  _hx_r_pre_hed=();  _hx_r_pre_pri=()
  _hx_r_post_buf=(); _hx_r_post_anc=(); _hx_r_post_hed=(); _hx_r_post_pri=()
  _hx_tx_active=0
  _hx_tx_buf=''
  _hx_tx_anc=''
  _hx_tx_hed=''
  _hx_tx_pri=1
  return 0
}

# Apply disjoint left-to-right edits specified in _hx_ed_from, _hx_ed_to, _hx_ed_rep.
# Populates _hx_ed_new_from and _hx_ed_new_to with post-edit offsets.
# Pass $1=1 to begin an undo transaction before mutating (default 1).
_hx_apply_edits() {
  emulate -L zsh
  local -i do_split=${1:-1}
  local -i n=$#_hx_ed_from orig_len=$#BUFFER
  (( n == 0 )) && return 0

  if (( do_split && ! _hx_tx_active )); then
    _hx_undo_begin
  fi

  local -i k f t tc
  local prefix suffix rep
  for (( k = n; k >= 1; k-- )); do
    f=${_hx_ed_from[$k]}
    t=${_hx_ed_to[$k]}
    rep=${_hx_ed_rep[$k]}
    (( f < 0 )) && f=0
    (( f > $#BUFFER )) && f=$#BUFFER
    tc=$(( t > $#BUFFER ? $#BUFFER : t ))
    (( tc < f )) && tc=$f
    if (( f > 0 )); then
      prefix=${BUFFER[1,$f]}
    else
      prefix=''
    fi
    if (( tc < $#BUFFER )); then
      suffix=${BUFFER[$(( tc + 1 )),-1]}
    else
      suffix=''
    fi
    BUFFER="${prefix}${rep}${suffix}"
  done

  _hx_ed_new_from=()
  _hx_ed_new_to=()
  local -i delta=0 old_len new_len nf nt
  for (( k = 1; k <= n; k++ )); do
    f=${_hx_ed_from[$k]}
    t=${_hx_ed_to[$k]}
    (( f < 0 )) && f=0
    (( f > orig_len )) && f=$orig_len
    tc=$(( t > orig_len ? orig_len : t ))
    (( tc < f )) && tc=$f
    old_len=$(( tc - f ))
    new_len=${#_hx_ed_rep[$k]}
    nf=$(( f + delta ))
    nt=$(( nf + new_len ))
    _hx_ed_new_from[$k]=$nf
    _hx_ed_new_to[$k]=$nt
    (( delta += new_len - old_len ))
  done
  return 0
}
