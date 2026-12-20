#!/usr/bin/env zsh
# Unit test suite for zsh-helix core engine, motions, objects, editing, multi-cursor, and UI helpers.
set -euo pipefail

plugin_dir=${1:?usage: run-unit.zsh <plugin-dir>}

setopt warn_create_global

typeset -gi _t_pass=0 _t_fail=0

# Mock ZLE globals used outside an active ZLE loop.
typeset -g  BUFFER=''
typeset -g  LBUFFER=''
typeset -g  RBUFFER=''
typeset -g  POSTDISPLAY=''
typeset -g  PREDISPLAY=''
typeset -gi CURSOR=0
typeset -gi REGION_ACTIVE=0
typeset -gi ZLE_RECURSIVE=0
typeset -ga region_highlight=()
typeset -ga zle_highlight=()
typeset -g  KEYS=''
typeset -g  KEYMAP=hx-normal

source "$plugin_dir/zsh-helix.plugin.zsh"

assert_eq() {
  local name=$1 expected=$2 actual=$3
  if [[ $actual == $expected ]]; then
    (( _t_pass += 1 ))
  else
    (( _t_fail += 1 ))
    print -ru2 -- "FAIL [$name]: expected ${(qqq)expected}, got ${(qqq)actual}"
  fi
}

sels_str() {
  local -a parts=()
  local -i k
  for (( k = 1; k <= $#_hx_anc; k++ )); do
    parts+=("${_hx_anc[$k]}:${_hx_hed[$k]}")
  done
  REPLY="${(j:,:)parts}@${_hx_pri}"
}

setup_buf() {
  BUFFER=$1
  local -i pos=${2:-0}
  _hx_mode=normal
  _hx_insert_mc=0
  _hx_ins_pos=()
  _hx_ins_kind=point
  _hx_ins_span=()
  _hx_ins_anc=()
  _hx_ins_orig_left=''
  _hx_ins_orig_right=''
  _hx_yank=()
  _hx_last_regex=''
  POSTDISPLAY=''
  _hx_undo_clear
  _hx_reset_single $pos
}

# Core invariants: sort, merge overlapping, preserve adjacent
setup_buf "abcdefgh" 0
_hx_anc=(5 0 2)
_hx_hed=(7 3 4)
_hx_pri=3
_hx_normalize
sels_str
assert_eq "normalize sort+merge overlapping" "0:4,5:7@1" "$REPLY"
assert_eq "normalize syncs CURSOR" "3" "$CURSOR"

setup_buf "abcdef" 0
_hx_anc=(0 3)
_hx_hed=(3 6)
_hx_pri=2
_hx_normalize
sels_str
assert_eq "normalize keeps adjacent separate" "0:3,3:6@2" "$REPLY"
assert_eq "normalize adjacent CURSOR" "5" "$CURSOR"

# Extend across anchor (v l h h l)
setup_buf "abcdef" 3
_hx_mode=select
_hx_motion_right 1
sels_str; assert_eq "select right" "3:5@1" "$REPLY"
_hx_motion_left 1
sels_str; assert_eq "select back to anchor" "3:4@1" "$REPLY"
_hx_motion_left 1
sels_str; assert_eq "select left across anchor" "4:2@1" "$REPLY"
_hx_motion_left 1
sels_str; assert_eq "select further left" "4:1@1" "$REPLY"
_hx_motion_right 1
sels_str; assert_eq "select right back toward anchor" "4:2@1" "$REPLY"

# Helix word motions: w, W, e, E, b, B
setup_buf "foo_bar.baz   qux" 0
_hx_motion_word_next_start 0 0
sels_str; assert_eq "w 1 (foo_bar)" "0:7@1" "$REPLY"
_hx_motion_word_next_start 0 0
sels_str; assert_eq "w 2 (.)" "7:8@1" "$REPLY"
_hx_motion_word_next_start 0 0
sels_str; assert_eq "w 3 (baz   )" "8:14@1" "$REPLY"
_hx_motion_word_next_start 0 0
sels_str; assert_eq "w 4 (qux)" "14:17@1" "$REPLY"

setup_buf "foo_bar.baz   qux" 0
_hx_motion_word_next_start 1 0
sels_str; assert_eq "W 1 (foo_bar.baz   )" "0:14@1" "$REPLY"
_hx_motion_word_next_start 1 0
sels_str; assert_eq "W 2 (qux)" "14:17@1" "$REPLY"

setup_buf "foo.bar   baz" 0
_hx_motion_word_next_end 0 0
sels_str; assert_eq "e 1 (foo)" "0:3@1" "$REPLY"
_hx_motion_word_next_end 0 0
sels_str; assert_eq "e 2 (.)" "3:4@1" "$REPLY"
_hx_motion_word_next_end 0 0
sels_str; assert_eq "e 3 (bar)" "4:7@1" "$REPLY"
_hx_motion_word_next_end 0 0
sels_str; assert_eq "e 4 (   baz)" "7:13@1" "$REPLY"

setup_buf "foo bar baz" 8
_hx_motion_word_prev_start 0 0
sels_str; assert_eq "b from baz" "8:4@1" "$REPLY"
_hx_delete_selections 1 0
assert_eq "bd deletes 'bar '" "foo baz" "$BUFFER"

# Count + w
setup_buf "one two three four" 0
_hx_count=2
_hx_motion_word_next_start 0 0
sels_str; assert_eq "2w selects two" "4:8@1" "$REPLY"

# Find / till (f, t, F, T, Alt-.)
setup_buf "a/b/c/d" 0
_hx_motion_find_char f '/' 0
sels_str; assert_eq "f /" "0:2@1" "$REPLY"
_hx_motion_repeat_find 0
sels_str; assert_eq "repeat f /" "1:4@1" "$REPLY"

setup_buf "abcde/fgh/i" 0
_hx_motion_find_char t '/' 0
sels_str; assert_eq "t /" "0:5@1" "$REPLY"
_hx_motion_repeat_find 0
sels_str; assert_eq "repeat t / skips adjacent /" "4:9@1" "$REPLY"

setup_buf "a/b/c" 4
_hx_motion_find_char F '/' 0
sels_str; assert_eq "F /" "5:3@1" "$REPLY"
_hx_motion_find_char T '/' 0
sels_str; assert_eq "T /" "4:2@1" "$REPLY"

# Find / till newline (including virtual trailing newline at EOL)
setup_buf "echo hello world" 5
_hx_motion_find_char t $'\n' 0
sels_str; assert_eq "t<Enter> selects to end of single-line buffer" "5:16@1" "$REPLY"
_hx_motion_find_char t $'\n' 0
sels_str; assert_eq "t<Enter> at last char of last line stays put" "5:16@1" "$REPLY"

setup_buf "echo hello" 5
_hx_motion_find_char f $'\n' 0
sels_str; assert_eq "f<Enter> reaches virtual trailing newline" "5:11@1" "$REPLY"

setup_buf $'foo\nbar' 0
_hx_motion_find_char t $'\n' 0
sels_str; assert_eq "t<Enter> multiline selects to end of line 1" "0:3@1" "$REPLY"
_hx_motion_repeat_find 0
sels_str; assert_eq "repeat t<Enter> advances to end of line 2" "2:7@1" "$REPLY"

setup_buf $'foo\nbar' 6
_hx_motion_find_char T $'\n' 0
sels_str; assert_eq "T<Enter> backward selects to start of line 2" "7:4@1" "$REPLY"
_hx_motion_find_char F $'\n' 0
sels_str; assert_eq "F<Enter> backward selects to newline" "5:3@1" "$REPLY"

# Multiline, sticky col, x, X, %, goto
setup_buf $'abcdef\nx\n123456' 4
_hx_motion_vertical 1 0 0
assert_eq "j onto short line clamps to x" "7" "$CURSOR"
_hx_motion_vertical 1 0 0
assert_eq "j restores sticky col 4" "13" "$CURSOR"

setup_buf $'first\nsecond\nthird' 1
_hx_motion_extend_line
sels_str; assert_eq "x selects first line incl nl" "0:6@1" "$REPLY"
_hx_motion_extend_line
sels_str; assert_eq "second x extends to second line" "0:13@1" "$REPLY"

setup_buf $'  hello world' 7
_hx_goto_first_nonblank 0
assert_eq "gs jumps to first nonblank" "2" "$CURSOR"
_hx_goto_line_start 0
assert_eq "gh jumps to line start" "0" "$CURSOR"
_hx_goto_line_end 0
assert_eq "gl jumps to last char" "12" "$CURSOR"

setup_buf $'line1\nline2\nline3' 0
_hx_count=2
_hx_goto_first_line 0
assert_eq "2gg jumps to line 2" "6" "$CURSOR"
_hx_goto_last_line 0
assert_eq "ge jumps to last line" "12" "$CURSOR"

# Selection collapse / flip / forward
setup_buf "abcdef" 0
_hx_anc=(5); _hx_hed=(1); _hx_normalize
_hx_flip_selections
sels_str; assert_eq "Alt-; flips backward to forward" "1:5@1" "$REPLY"
_hx_flip_selections
_hx_ensure_forward
sels_str; assert_eq "Alt-: ensures forward" "1:5@1" "$REPLY"
_hx_collapse_selection
sels_str; assert_eq "; collapses to cursor cell" "4:5@1" "$REPLY"

# Autosuggestions in Normal mode: l/gl accept at EOL, w does not
setup_buf "git status" 9
POSTDISPLAY=" --short"
_hx_motion_word_next_start 0 0
assert_eq "w does not swallow autosuggestion" "git status" "$BUFFER"
assert_eq "POSTDISPLAY intact after w" " --short" "$POSTDISPLAY"
_hx_motion_right 0
assert_eq "l at EOL accepts autosuggestion" "git status --short" "$BUFFER"
assert_eq "POSTDISPLAY cleared after l accept" "" "$POSTDISPLAY"

# Bracket matching & text objects
setup_buf "fn(a, (b + c), d)" 2
_hx_match_bracket 0
assert_eq "mm jumps outer ( to )" "16" "$CURSOR"
_hx_match_bracket 0
assert_eq "mm jumps outer ) back to (" "2" "$CURSOR"

setup_buf "fn(a, (b + c), d)" 8
_hx_select_textobject inner '('
sels_str; assert_eq "mi( selects inner parens" "7:12@1" "$REPLY"
_hx_select_textobject around '('
sels_str; assert_eq "ma( selects around parens" "6:13@1" "$REPLY"

# Empty pair mi( must not select closing delimiter
setup_buf "fn()" 2
_hx_select_textobject inner '('
sels_str; assert_eq "mi( on empty () is safe noop" "2:3@1" "$REPLY"

setup_buf 'echo "say \"hi\"" end' 10
_hx_select_textobject inner '"'
sels_str; assert_eq "mi\" handles escaped quotes" "6:16@1" "$REPLY"
_hx_select_textobject around '"'
sels_str; assert_eq "ma\" around escaped quotes" "5:17@1" "$REPLY"

setup_buf "alpha beta gamma" 7
_hx_select_textobject inner 'w'
sels_str; assert_eq "miw selects beta" "6:10@1" "$REPLY"
_hx_select_textobject around 'w'
sels_str; assert_eq "maw selects beta + space" "6:11@1" "$REPLY"

# Surround add / delete / replace
setup_buf "echo hello world" 5
_hx_select_textobject inner 'w'
_hx_surround_add '"'
assert_eq "ms\" wraps word" 'echo "hello" world' "$BUFFER"
_hx_surround_replace '"' '('
assert_eq "mr\"( replaces surround" 'echo (hello) world' "$BUFFER"
_hx_surround_delete '('
assert_eq "md( deletes surround" 'echo hello world' "$BUFFER"

# Editing: yank, Y (joined), paste, replace, case, join, indent
setup_buf "foo bar foo" 0
_hx_motion_select_all
_hx_select_regex_apply "foo"
assert_eq "s matched two foos" "2" "$#_hx_anc"
_hx_yank_selections 1 0
assert_eq "Y joins selections with nl" $'foo\nfoo' "${_hx_yank[1]}"

setup_buf "foo bar baz" 0
_hx_select_textobject inner 'w'
_hx_yank_selections 0 0
_hx_paste_selections after 0
assert_eq "p pastes after selection" "foofoo bar baz" "$BUFFER"
_hx_paste_selections before 0
assert_eq "P pastes before selection" "foofoofoo bar baz" "$BUFFER"

setup_buf "Hello World" 0
_hx_motion_select_all
_hx_transform_case switch
assert_eq "~ switches case" "hELLO wORLD" "$BUFFER"
_hx_transform_case lower
assert_eq "\` lowercases" "hello world" "$BUFFER"
_hx_transform_case upper
assert_eq "Alt-\` uppercases" "HELLO WORLD" "$BUFFER"

setup_buf "abcde" 1
_hx_anc=(1); _hx_hed=(4); _hx_normalize
_hx_replace_chars 'x'
assert_eq "r replaces chars in selection" "axxxe" "$BUFFER"

setup_buf $'foo\n   bar\n  baz' 0
_hx_motion_select_all
_hx_join_lines
assert_eq "J joins lines with single spaces" "foo bar baz" "$BUFFER"

setup_buf $'a\nb' 0
_hx_motion_select_all
_hx_indent_lines indent
assert_eq "> indents all lines" $'  a\n  b' "$BUFFER"
_hx_indent_lines unindent
assert_eq "< unindents all lines" $'a\nb' "$BUFFER"

# Multi-cursor: C, Alt-C, s, S, Alt-s, ,, Alt-,, (), Alt-()
setup_buf $'foo 1\n\nfoo 2\nfoo 3' 0
_hx_copy_selection_line 1
sels_str; assert_eq "C copies skipping shorter blank line" "0:1,7:8@2" "$REPLY"
_hx_copy_selection_line 1
sels_str; assert_eq "C copies onto third line" "0:1,7:8,13:14@3" "$REPLY"
_hx_rotate_primary 1
assert_eq ") rotates primary wrap" "1" "$_hx_pri"
_hx_rotate_primary -1
assert_eq "( rotates primary back" "3" "$_hx_pri"
_hx_remove_primary
assert_eq "Alt-, removes primary" "2" "$#_hx_anc"
_hx_keep_primary
assert_eq ", keeps primary only" "1" "$#_hx_anc"

setup_buf "one,two,three" 0
_hx_motion_select_all
_hx_split_regex_apply ","
assert_eq "S splits on comma into 3" "3" "$#_hx_anc"
_hx_rotate_contents 1
assert_eq "Alt-) rotates selection contents forward" "three,one,two" "$BUFFER"
_hx_rotate_contents -1
assert_eq "Alt-( rotates selection contents back" "one,two,three" "$BUFFER"

setup_buf $'alpha\nbeta\ngamma' 0
_hx_motion_select_all
_hx_split_on_newlines
assert_eq "Alt-s splits multiline into 3" "3" "$#_hx_anc"

# Multi-cursor Insert typing + backspace + delete + exit
setup_buf "foo bar foo" 0
_hx_motion_select_all
_hx_select_regex_apply "foo"
_hx_delete_selections 1 1
assert_eq "mc c deletes both foos" " bar " "$BUFFER"
assert_eq "mc c activates insert_mc" "1" "$_hx_insert_mc"
KEYS="X"; _hx_mc_self_insert
KEYS="Y"; _hx_mc_self_insert
assert_eq "mc insert types at all cursors" "XY bar XY" "$BUFFER"
_hx_mc_backward_delete
assert_eq "mc backspace deletes at all cursors" "X bar X" "$BUFFER"
_hx_exit_insert
assert_eq "mc exit insert preserves 2 cursors" "2" "$#_hx_anc"
assert_eq "mc exit insert disables insert_mc" "0" "$_hx_insert_mc"
sels_str; assert_eq "mc c exit stays at insertion points (no p--)" "1:2,7:8@1" "$REPLY"

# Highlight layering & native ZLE fallback when ZSH_HELIX_STYLE_* unset
unset ZSH_HELIX_STYLE_SELECTION ZSH_HELIX_STYLE_PRIMARY_SELECTION ZSH_HELIX_STYLE_SECONDARY_CURSOR
zle_highlight=()
setup_buf "echo hello" 0
_hx_anc=(0); _hx_hed=(4); _hx_normalize
region_highlight=("0 4 fg=green memo=zsh-syntax-highlighting")
_hx_zle_line_pre_redraw
assert_eq "syntax highlight preserved" "0 4 fg=green memo=zsh-syntax-highlighting" "${region_highlight[1]}"
assert_eq "unset style defaults to standout" "0 4 standout memo=zsh-helix" "${region_highlight[2]}"

# Respects zle_highlight region when ZSH_HELIX_STYLE_* unset
zle_highlight=("region:bg=blue")
_hx_zle_line_pre_redraw
assert_eq "inherits zle_highlight region" "0 4 bg=blue memo=zsh-helix" "${region_highlight[2]}"

# Custom ZSH_HELIX_STYLE_* overrides dynamically
ZSH_HELIX_STYLE_PRIMARY_SELECTION="bg=#2d4f67"
_hx_zle_line_pre_redraw
assert_eq "custom style overrides" "0 4 bg=#2d4f67 memo=zsh-helix" "${region_highlight[2]}"

# Secondary cursor highlighting in multi-cursor mode
ZSH_HELIX_STYLE_SECONDARY_CURSOR="fg=#223249,bg=#7aa89f"
_hx_anc=(0 5); _hx_hed=(4 10); _hx_pri=1; _hx_normalize
_hx_zle_line_pre_redraw
local joined_hl="${(j:|:)region_highlight}"
[[ $joined_hl == *"9 10 fg=#223249,bg=#7aa89f memo=zsh-helix"* ]] \
  && (( _t_pass += 1 )) \
  || { (( _t_fail += 1 )); print -ru2 -- "FAIL [secondary cursor highlight]: $joined_hl"; }

# Stock Helix defaults: Y is unbound in hx-normal and hx-select, Space Y is hx-clip-yank-main
assert_eq "stock hx-normal leaves Y unbound" "" "$(bindkey -M hx-normal 'Y' 2>/dev/null | grep -v undefined-key || true)"
assert_eq "stock hx-select leaves Y unbound" "" "$(bindkey -M hx-select 'Y' 2>/dev/null | grep -v undefined-key || true)"
assert_eq "stock Space Y binds hx-clip-yank-main" '"Y" hx-clip-yank-main' "$(bindkey -M hx-space 'Y')"

# Stock Space Y yanks only primary selection
setup_buf "alpha beta gamma" 0
_hx_anc=(0 6 11); _hx_hed=(5 10 16); _hx_pri=2; _hx_normalize
_hx_clipboard_probed=1; _hx_clipboard_copy=''
_hx_yank_main_clipboard
assert_eq "yank_main_clipboard yanks only primary" "beta" "${_hx_yank[1]}"

# Live minibuffer preview highlights all 5 g matches before Enter
setup_buf "ggggg" 0
_hx_motion_select_all
_hx_mb_mode=select
_hx_mb_orig_buf=$BUFFER
_hx_mb_p_off=0
_hx_mb_prompt_start=6
_hx_mb_prompt_end=14
_hx_mb_base_hl=()
ZLE_RECURSIVE=1
BUFFER="g"
region_highlight=("0 1 fg=red memo=zsh-syntax-highlighting")
_hx_zle_line_pre_redraw
joined_hl="${(j:|:)region_highlight}"
[[ $joined_hl != *"memo=zsh-syntax-highlighting"* ]] \
  && (( _t_pass += 1 )) \
  || { (( _t_fail += 1 )); print -ru2 -- "FAIL [minibuffer strips red syntax hl]: $joined_hl"; }
[[ $joined_hl == *"P0 1 bg=#2d4f67 memo=zsh-helix"* && $joined_hl == *"P4 5 fg=#223249,bg=#7aa89f memo=zsh-helix"* ]] \
  && (( _t_pass += 1 )) \
  || { (( _t_fail += 1 )); print -ru2 -- "FAIL [minibuffer live preview highlights all g]: $joined_hl"; }
# Invalid partial regex during typing does not error or add match highlights
BUFFER="[a-z"
region_highlight=()
_hx_zle_line_pre_redraw
assert_eq "invalid partial regex emits only prompt highlight" "P6 14 bold memo=zsh-helix" "${(j:|:)region_highlight}"
ZLE_RECURSIVE=0
_hx_mb_mode=''

# gw (goto_word): word detection, cursor skip, proximity sorting, overlay & jump
# Word classes: [[:alnum:]_]{2,} included; 1-char words and punctuation runs excluded.
setup_buf 'a bb ccc foo_bar foo-bar 123 /usr/bin --flag=val x __ a1 && || ::' 0
_hx_gw_prepare
assert_eq "gw word count" "12" "$#_hx_gw_starts"
assert_eq "gw starts skip 1-char and punct" "2 5 9 17 21 25 30 34 40 45 51 54" "${_hx_gw_starts[*]}"
assert_eq "gw ends match full words" "4 8 16 20 24 28 33 37 44 48 53 56" "${_hx_gw_ends[*]}"
assert_eq "gw closest word gets aa" "aa" "${_hx_gw_labels[1]}"
assert_eq "gw farthest word gets al" "al" "${_hx_gw_labels[12]}"

# Primary cursor inside word skips that word (start, middle, end), but space/EOL/secondary cursor does not.
setup_buf "alpha beta gamma" 0
_hx_gw_prepare
assert_eq "gw skips word at start" "6 11" "${_hx_gw_starts[*]}"
setup_buf "alpha beta gamma" 2
_hx_gw_prepare
assert_eq "gw skips word at middle" "6 11" "${_hx_gw_starts[*]}"
setup_buf "alpha beta gamma" 4
_hx_gw_prepare
assert_eq "gw skips word at last char" "6 11" "${_hx_gw_starts[*]}"
setup_buf "alpha beta gamma" 5
_hx_gw_prepare
assert_eq "gw keeps both words from separating space" "0 6 11" "${_hx_gw_starts[*]}"
assert_eq "gw proximity from space: beta=aa alpha=ab gamma=ac" "ab aa ac" "${_hx_gw_labels[*]}"

setup_buf "singleword" 10
_hx_gw_prepare
assert_eq "gw at virtual EOL still labels word" "0" "${_hx_gw_starts[*]}"
assert_eq "gw single word gets 2-char aa" "aa" "${_hx_gw_labels[1]}"

setup_buf "alpha beta gamma delta" 0
_hx_anc=(0 17); _hx_hed=(5 22); _hx_pri=1; _hx_normalize
_hx_gw_prepare
assert_eq "gw keeps secondary cursor word" "6 11 17" "${_hx_gw_starts[*]}"

# 0 candidate words returns non-zero cleanly
setup_buf "a b c -- &&" 0
if _hx_gw_prepare; then
  (( _t_fail += 1 )); print -ru2 -- "FAIL [gw 0 words should return 1]"
else
  (( _t_pass += 1 ))
fi

# Equidistant tie-break prefers word ahead of cursor (matches Helix 25.07.1)
setup_buf "aa xx bb" 3
_hx_gw_prepare
assert_eq "gw equidistant prefers forward" "ab aa" "${_hx_gw_labels[*]}"

# Multiline proximity sorting
setup_buf $'one two three\nfour five six\nseven eight nine' 33
_hx_gw_prepare
assert_eq "gw multiline closest is eight (aa)" "aa" "${_hx_gw_labels[8]}"
assert_eq "gw multiline second is seven (ab)" "ab" "${_hx_gw_labels[7]}"
assert_eq "gw multiline third is nine (ac)" "ac" "${_hx_gw_labels[9]}"
assert_eq "gw multiline farthest is one (ai)" "ai" "${_hx_gw_labels[1]}"

# Rollover past 26 words (aa..az, ba..bd)
local -a w30=()
local -i wi
for (( wi = 1; wi <= 30; wi++ )); do
  w30+=("w${(l:2::0:)wi}")
done
setup_buf "${(j: :)w30}" 119
_hx_gw_prepare
assert_eq "gw 30 words count" "30" "$#_hx_gw_starts"
assert_eq "gw 30th closest (w30) is aa" "aa" "${_hx_gw_labels[30]}"
assert_eq "gw 26th closest (w05) is az" "az" "${_hx_gw_labels[5]}"
assert_eq "gw 27th closest (w04) is ba" "ba" "${_hx_gw_labels[4]}"
assert_eq "gw 30th (w01) is bd" "bd" "${_hx_gw_labels[1]}"
_hx_gw_has_prefix "b" && (( _t_pass += 1 )) || { (( _t_fail += 1 )); print -ru2 -- "FAIL [gw prefix b]"; }
_hx_gw_has_prefix "z" && { (( _t_fail += 1 )); print -ru2 -- "FAIL [gw prefix z should fail]"; } || (( _t_pass += 1 ))
_hx_gw_lookup "bd"
assert_eq "gw lookup bd -> index 1" "1" "$REPLY"

# Custom alphabet with punctuation and duplicate deduplication
ZSH_HELIX_JUMP_LABEL_ALPHABET=';jjf'
setup_buf "one two three four five" 0
_hx_gw_prepare
assert_eq "gw custom alphabet dedups and uses ;" ";; ;j ;f j;" "${_hx_gw_labels[*]}"
_hx_gw_has_prefix ';' && (( _t_pass += 1 )) || { (( _t_fail += 1 )); print -ru2 -- "FAIL [gw prefix ;]"; }
_hx_gw_lookup ';f'
assert_eq "gw lookup ;f -> index 3" "3" "$REPLY"
ZSH_HELIX_JUMP_LABEL_ALPHABET='abcdefghijklmnopqrstuvwxyz'

# Overlay builder: length invariant, exact 2-char replacement, preserves $, \, newlines
setup_buf $'echo $HOME\nalpha\\beta' 0
_hx_gw_prepare
_hx_gw_build_overlay "$BUFFER" "bold,standout"
assert_eq "gw overlay preserves length" "$#BUFFER" "$#_hx_gw_overlay_buf"
assert_eq "gw overlay replaces first 2 chars only" $'echo $aaME\nabpha\\acta' "$_hx_gw_overlay_buf"
assert_eq "gw overlay highlight count" "3" "$#_hx_gw_overlay_hl"
assert_eq "gw overlay highlight span 1" "6 8 bold,standout memo=zsh-helix" "${_hx_gw_overlay_hl[1]}"

# Jump selection semantics: Normal full-word select + collapse; Select fwd/bwd extend + collapse
setup_buf "alpha beta gamma delta" 0
_hx_anc=(0 17); _hx_hed=(5 22); _hx_pri=1; _hx_normalize
_hx_gw_apply_jump 11 16 0
sels_str; assert_eq "gw normal selects full word and collapses mc" "11:16@1" "$REPLY"
assert_eq "gw normal cursor at word end-1" "15" "$CURSOR"

setup_buf "alpha beta gamma delta" 0
_hx_gw_apply_jump 11 16 1
sels_str; assert_eq "gw select forward extends anchor to word end" "0:16@1" "$REPLY"

setup_buf "alpha beta gamma delta" 21
_hx_gw_apply_jump 6 10 1
sels_str; assert_eq "gw select backward extends anchor to word start" "22:6@1" "$REPLY"

setup_buf "alpha beta gamma delta" 0
_hx_anc=(0 17); _hx_hed=(5 22); _hx_pri=1; _hx_normalize
_hx_gw_apply_jump 6 10 1
sels_str; assert_eq "gw mc select extends primary and collapses" "0:10@1" "$REPLY"

assert_eq "hx-goto binds w to hx-goto-word" '"w" hx-goto-word' "$(bindkey -M hx-goto 'w')"

# Undo / redo selection restoration (reported chickennugget/zellij BykeRu bug & chains/branches)
setup_buf $'chickennugget\nzellij' 20
_hx_motion_word_prev_start 1 0
_hx_yank_selections 0 0
_hx_motion_vertical -1 0 0
_hx_motion_word_next_end 0 0
sels_str; assert_eq "Byke selects chickennugget" "0:13@1" "$REPLY"
_hx_paste_selections replace 0
assert_eq "BykeR replaces chickennugget with zellij" $'zellij\nzellij' "$BUFFER"
sels_str; assert_eq "BykeR selects zellij" "0:6@1" "$REPLY"
_hx_undo
assert_eq "BykeRu restores chickennugget buffer" $'chickennugget\nzellij' "$BUFFER"
sels_str; assert_eq "BykeRu restores full chickennugget selection" "0:13@1" "$REPLY"
assert_eq "BykeRu restores CURSOR on t" "12" "$CURSOR"
_hx_redo
assert_eq "BykeRuU redoes zellij buffer" $'zellij\nzellij' "$BUFFER"
sels_str; assert_eq "BykeRuU restores zellij selection" "0:6@1" "$REPLY"

# Reverse: short text replaced with longer text, then undo/redo
setup_buf $'zellij\nchickennugget' 20
_hx_motion_word_prev_start 1 0
_hx_yank_selections 0 0
_hx_motion_vertical -1 0 0
_hx_motion_word_next_end 0 0
_hx_paste_selections replace 0
sels_str; assert_eq "short->long R selects full longer text" "0:13@1" "$REPLY"
_hx_undo
assert_eq "short->long Ru restores zellij buffer" $'zellij\nchickennugget' "$BUFFER"
sels_str; assert_eq "short->long Ru restores zellij selection" "0:6@1" "$REPLY"
_hx_redo
sels_str; assert_eq "short->long RuU restores full chickennugget selection" "0:13@1" "$REPLY"

# Chained & branched undo/redo, counted 2u/2U, no-op i+Esc preserving redo, custom IFS=''
setup_buf "hello world" 0
_hx_select_textobject inner w
_hx_yank_selections 0 0
_hx_delete_selections 1 0
assert_eq "chain edit1 buf" " world" "$BUFFER"
_hx_paste_selections after 0
assert_eq "chain edit2 buf" " helloworld" "$BUFFER"
# No-op insert session must not wipe redo after undo
_hx_undo
assert_eq "chain u1 buf" " world" "$BUFFER"
_hx_insert_before
_hx_exit_insert
_hx_redo
assert_eq "noop i+Esc preserved redo" " helloworld" "$BUFFER"
_hx_count=2; _hx_undo
assert_eq "2u restores initial buffer" "hello world" "$BUFFER"
sels_str; assert_eq "2u restores initial word selection" "0:5@1" "$REPLY"
_hx_undo
assert_eq "u at bottom is safe noop" "hello world" "$BUFFER"
_hx_count=2; _hx_redo
assert_eq "2U redoes both edits" " helloworld" "$BUFFER"
_hx_redo
assert_eq "U at top is safe noop" " helloworld" "$BUFFER"
# Branching clears redo
_hx_undo
_hx_anc=(0); _hx_hed=(6); _hx_normalize
_hx_delete_selections 1 0
assert_eq "branch edit3 empties buffer" "" "$BUFFER"
_hx_redo
assert_eq "branch edit3 cleared old redo" "" "$BUFFER"
_hx_undo
assert_eq "undo back from empty buffer works" " world" "$BUFFER"

# Multi-cursor atomic undo/redo under empty IFS
setup_buf "foo bar foo" 0
_hx_motion_select_all
_hx_select_regex_apply "foo"
() {
  local IFS=''
  _hx_delete_selections 1 1
  KEYS="X"; _hx_mc_self_insert
  _hx_exit_insert
  assert_eq "IFS='' mc edit buf" "X bar X" "$BUFFER"
  _hx_undo
  assert_eq "IFS='' mc undo buf" "foo bar foo" "$BUFFER"
  sels_str; assert_eq "IFS='' mc undo restores both foos" "0:3,8:11@1" "$REPLY"
  _hx_redo
  assert_eq "IFS='' mc redo buf" "X bar X" "$BUFFER"
  sels_str; assert_eq "IFS='' mc redo restores both cursors" "1:2,7:8@1" "$REPLY"
}

# Autosuggestion accept undo (l, gl, A)
setup_buf "git status" 9
POSTDISPLAY=" --short"
_hx_motion_right 0
assert_eq "l autosuggest buf" "git status --short" "$BUFFER"
_hx_undo
assert_eq "l autosuggest undo" "git status" "$BUFFER"

setup_buf "git status" 9
POSTDISPLAY=" --branch"
_hx_append_line_end
BUFFER+=" -v"; CURSOR=$#BUFFER
_hx_exit_insert
assert_eq "A autosuggest+type buf" "git status --branch -v" "$BUFFER"
_hx_undo
assert_eq "A autosuggest+type atomic undo" "git status" "$BUFFER"

# Strict Helix Insert-mode exit: i, a, I, A, o, O, c, arrows, Delete, BS past anchor, virtual EOL
setup_buf "echo hello world" 5
_hx_select_textobject inner w
_hx_insert_before
BUFFER="echo XYhello world"; CURSOR=7
_hx_exit_insert
sels_str; assert_eq "i on fwd hello + XY + Esc keeps backward hello" "12:7@1" "$REPLY"
assert_eq "i + XY + Esc cursor on h" "7" "$CURSOR"

setup_buf "echo hello world" 5
_hx_select_textobject inner w
_hx_flip_selections
_hx_insert_before
BUFFER="echo XYhello world"; CURSOR=7
_hx_exit_insert
sels_str; assert_eq "i on bwd hello + XY + Esc keeps backward hello" "12:7@1" "$REPLY"

setup_buf "echo hello world" 5
_hx_select_textobject inner w
_hx_insert_before
BUFFER="echohello world"; CURSOR=4
_hx_exit_insert
sels_str; assert_eq "i + BS + Esc keeps hello" "9:4@1" "$REPLY"

setup_buf "echo hello world" 5
_hx_select_textobject inner w
_hx_insert_before
BUFFER="echo XYhello world"; CURSOR=6
_hx_exit_insert
sels_str; assert_eq "i + XY + Left + Esc collapses to Y" "6:7@1" "$REPLY"

# Live pre-redraw tracking: i + Right + Left collapses; i + Delete shrinks; a + BS past anchor collapses
setup_buf "echo hello world" 5
_hx_select_textobject inner w
_hx_insert_before
CURSOR=6; _hx_zle_line_pre_redraw
CURSOR=5; _hx_zle_line_pre_redraw
_hx_exit_insert
sels_str; assert_eq "i + Right + Left + Esc collapses to h" "5:6@1" "$REPLY"

setup_buf "echo hello world" 5
_hx_select_textobject inner w
_hx_insert_before
BUFFER="echo ello world"; CURSOR=5; _hx_zle_line_pre_redraw
_hx_exit_insert
sels_str; assert_eq "i + Delete + Esc shrinks to ello" "9:5@1" "$REPLY"

setup_buf "echo hello world" 5
_hx_select_textobject inner w
_hx_append_after
BUFFER="echo helloXY world"; CURSOR=12; _hx_zle_line_pre_redraw
_hx_exit_insert
sels_str; assert_eq "a + XY + Esc selects helloXY" "5:12@1" "$REPLY"
assert_eq "a + XY + Esc cursor on Y" "11" "$CURSOR"

setup_buf "echo hello world" 5
_hx_select_textobject inner w
_hx_append_after
BUFFER="echo hell world"; CURSOR=9; _hx_zle_line_pre_redraw
_hx_exit_insert
sels_str; assert_eq "a + BS + Esc selects hell" "5:9@1" "$REPLY"

setup_buf "ab cd" 3
_hx_select_textobject inner w
_hx_append_after
BUFFER="ab c"; CURSOR=4; _hx_zle_line_pre_redraw
BUFFER="ab "; CURSOR=3; _hx_zle_line_pre_redraw
BUFFER="ab"; CURSOR=2; _hx_zle_line_pre_redraw
BUFFER="ab xy"; CURSOR=5; _hx_zle_line_pre_redraw
_hx_exit_insert
sels_str; assert_eq "a + BS past anchor + type + Esc stays at virtual EOL" "5:6@1" "$REPLY"

setup_buf "hello" 5
_hx_append_after
BUFFER="helloXY"; CURSOR=7; _hx_zle_line_pre_redraw
_hx_exit_insert
sels_str; assert_eq "a at virtual EOL + XY + Esc stays at virtual EOL" "7:8@1" "$REPLY"

setup_buf "" 0
_hx_append_after
BUFFER="hi"; CURSOR=2; _hx_zle_line_pre_redraw
_hx_exit_insert
sels_str; assert_eq "a on empty buffer + hi + Esc stays at virtual EOL" "2:3@1" "$REPLY"

# Multi-cursor i, a, adjacent a, non-editing cursor shift, colliding cursors, ^W/^U/^K/Tab/arrows
setup_buf "foo bar foo" 0
_hx_motion_select_all
_hx_select_regex_apply "foo"
_hx_insert_before
KEYS="X"; _hx_mc_self_insert
KEYS="Y"; _hx_mc_self_insert
_hx_exit_insert
assert_eq "mc i + XY buf" "XYfoo bar XYfoo" "$BUFFER"
sels_str; assert_eq "mc i + XY + Esc keeps backward foos" "5:2,15:12@1" "$REPLY"

setup_buf "foo bar foo" 0
_hx_motion_select_all
_hx_select_regex_apply "foo"
_hx_append_after
KEYS="X"; _hx_mc_self_insert
KEYS="Y"; _hx_mc_self_insert
_hx_exit_insert
assert_eq "mc a + XY buf" "fooXY bar fooXY" "$BUFFER"
sels_str; assert_eq "mc a + XY + Esc selects fooXYs" "0:5,10:15@1" "$REPLY"

setup_buf "foobar" 0
_hx_anc=(0 3); _hx_hed=(3 6); _hx_pri=1; _hx_normalize
_hx_append_after
KEYS="X"; _hx_mc_self_insert
_hx_exit_insert
assert_eq "mc adjacent a + X buf" "fooXbarX" "$BUFFER"
sels_str; assert_eq "mc adjacent a + X + Esc keeps disjoint spans" "0:4,4:8@1" "$REPLY"

# Non-editing cursor shift on mc Delete (cursor 2 at EOL shifts left when cursor 1 deletes)
setup_buf "abcde" 0
_hx_anc=(1 5); _hx_hed=(2 6); _hx_pri=2; _hx_normalize
_hx_insert_before
_hx_mc_delete_char
assert_eq "mc Delete with non-editing EOL cursor buf" "acde" "$BUFFER"
assert_eq "mc Delete shifts non-editing EOL cursor" "1 4" "${_hx_ins_pos[*]}"
_hx_exit_insert

# Colliding cursors merge cleanly on mc Backspace and ^A
setup_buf "abcd" 0
_hx_anc=(2 3); _hx_hed=(3 4); _hx_pri=1; _hx_normalize
_hx_insert_before
_hx_mc_backward_delete
assert_eq "mc colliding BS deletes disjointly" "ad" "$BUFFER"
assert_eq "mc colliding BS merges cursors" "1" "$#_hx_ins_pos"
_hx_exit_insert

# Disjoint mc ^W, ^U, ^K, Tab, and navigation widgets
setup_buf $'foo bar\nbaz qux' 0
_hx_anc=(7 15); _hx_hed=(8 16); _hx_pri=1; _hx_normalize
_hx_insert_before
_hx_mc_move_left
assert_eq "mc Left moves both cursors" "6 14" "${_hx_ins_pos[*]}"
_hx_mc_move_right
assert_eq "mc Right moves both cursors" "7 15" "${_hx_ins_pos[*]}"
_hx_mc_move_word_left
assert_eq "mc word-left moves to word starts" "4 12" "${_hx_ins_pos[*]}"
_hx_mc_move_word_right
assert_eq "mc word-right moves to word ends" "7 15" "${_hx_ins_pos[*]}"
_hx_mc_line_start
assert_eq "mc Home moves to line starts" "0 8" "${_hx_ins_pos[*]}"
_hx_mc_line_end
assert_eq "mc End moves to line ends" "7 15" "${_hx_ins_pos[*]}"
_hx_mc_backward_kill_word
assert_eq "mc ^W kills word at both cursors" $'foo \nbaz ' "$BUFFER"
_hx_mc_kill_to_bol
assert_eq "mc ^U kills to bol at both cursors" $'\n' "$BUFFER"
_hx_mc_insert_tab
assert_eq "mc Tab inserts at both cursors" $'\t\n\t' "$BUFFER"
_hx_exit_insert

# mc Up / Down vertical navigation stays in insert-mc and preserves columns
setup_buf $'abcdef\nxy\n123456' 0
_hx_anc=(4 14); _hx_hed=(5 15); _hx_pri=2; _hx_normalize
_hx_insert_before
_hx_mc_move_up
assert_eq "mc Up moves cursor 2 to clamped line 2 end" "4 9" "${_hx_ins_pos[*]}"
_hx_mc_move_down
assert_eq "mc Down moves both down a line" "9 12" "${_hx_ins_pos[*]}"
_hx_exit_insert

# C2: mc i (before) shrinks span when following cursor deletes into it, and on own Delete/^K
setup_buf "foo bar" 0
_hx_anc=(0 4); _hx_hed=(3 7); _hx_pri=1; _hx_normalize
_hx_insert_before
_hx_mc_backward_delete
_hx_mc_backward_delete
_hx_exit_insert
assert_eq "mc i sibling BS buf" "fobar" "$BUFFER"
sels_str; assert_eq "mc i sibling BS shrinks span 1 without merging" "2:0,5:2@1" "$REPLY"

setup_buf "foo bar" 0
_hx_anc=(0 4); _hx_hed=(3 7); _hx_pri=1; _hx_normalize
_hx_insert_before
_hx_mc_delete_char
_hx_exit_insert
assert_eq "mc i own Delete buf" "oo ar" "$BUFFER"
sels_str; assert_eq "mc i own Delete shrinks both spans" "2:0,5:3@1" "$REPLY"

setup_buf $'foo bar\nbaz qux' 0
_hx_anc=(0 8); _hx_hed=(3 11); _hx_pri=1; _hx_normalize
_hx_insert_before
_hx_mc_kill_to_eol
_hx_exit_insert
assert_eq "mc i ^K buf" $'\n' "$BUFFER"
sels_str; assert_eq "mc i ^K collapses spans cleanly" "0:1,1:2@1" "$REPLY"

setup_buf "aa bb cc" 0
_hx_anc=(3 6); _hx_hed=(4 7); _hx_pri=1; _hx_normalize
_hx_insert_before
_hx_mc_kill_to_bol
assert_eq "mc ^U on same line stays disjoint" "cc" "$BUFFER"
_hx_exit_insert

setup_buf "hello world" 0
_hx_anc=(0 6); _hx_hed=(1 7); _hx_pri=1; _hx_normalize
_hx_insert_before
_hx_mc_kill_to_eol
assert_eq "mc ^K on same line stays disjoint" "" "$BUFFER"
_hx_exit_insert

# Word motions across newlines (w, W, e, E, b, B)
setup_buf $'foo\nbar' 0
_hx_motion_word_next_start 0 0
_hx_motion_word_next_start 0 0
sels_str; assert_eq "w x2 across newline selects bar" "4:7@1" "$REPLY"

setup_buf $'foo\n\nbar' 0
_hx_motion_word_next_start 0 0
_hx_motion_word_next_start 0 0
sels_str; assert_eq "w x2 across blank line selects bar" "5:8@1" "$REPLY"

setup_buf $'foo\n  bar' 0
_hx_motion_word_next_start 0 0
_hx_motion_word_next_start 0 0
sels_str; assert_eq "w x2 across indented newline selects spaces" "4:6@1" "$REPLY"

setup_buf $'foo\nbar' 3
_hx_motion_word_next_start 0 0
sels_str; assert_eq "w starting ON newline selects bar" "4:7@1" "$REPLY"

setup_buf $'foo\n' 0
_hx_mode=select
_hx_motion_word_next_start 0 1
_hx_motion_word_next_start 0 1
sels_str; assert_eq "w at trailing newline in Select extends to virtual EOL" "0:5@1" "$REPLY"

setup_buf $'foo\n\nbar' 0
_hx_motion_word_next_end 0 0
_hx_motion_word_next_end 0 0
sels_str; assert_eq "e x2 across blank line selects bar" "5:8@1" "$REPLY"

setup_buf $'foo\n  bar' 0
_hx_motion_word_next_end 0 0
_hx_motion_word_next_end 0 0
sels_str; assert_eq "e x2 across indented newline selects '  bar'" "4:9@1" "$REPLY"

setup_buf $'foo\nbar' 4
_hx_motion_word_prev_start 0 0
sels_str; assert_eq "b across newline selects foo" "3:0@1" "$REPLY"

setup_buf $'foo\n\nbar' 5
_hx_motion_word_prev_start 0 0
sels_str; assert_eq "b across blank line selects foo" "3:0@1" "$REPLY"

setup_buf $'foo \nbar' 5
_hx_motion_word_prev_start 0 0
sels_str; assert_eq "b across trailing-space newline selects 'foo '" "4:0@1" "$REPLY"

setup_buf $'foo\n  bar' 6
_hx_motion_word_prev_start 0 0
sels_str; assert_eq "b across indented newline selects spaces" "6:4@1" "$REPLY"

setup_buf $'foo\nbar' 3
_hx_motion_word_prev_start 0 0
sels_str; assert_eq "b starting ON newline selects foo" "3:0@1" "$REPLY"

# Backward orientation on R and Alt-) / Alt-(, J span shrinking, Alt-J, case orientation
setup_buf "ab longerword" 0
_hx_yank=("longerword")
_hx_anc=(2); _hx_hed=(0); _hx_pri=1; _hx_normalize
_hx_paste_selections replace 0
sels_str; assert_eq "backward sel + R preserves backward orientation" "10:0@1" "$REPLY"

setup_buf "ab longerword" 0
_hx_anc=(2 13); _hx_hed=(0 3); _hx_pri=1; _hx_normalize
_hx_rotate_contents 1
sels_str; assert_eq "backward sels + Alt-) preserves backward orientation" "10:0,13:11@1" "$REPLY"

setup_buf $'foo\n   bar\nbaz' 0
_hx_motion_extend_line
_hx_motion_extend_line
_hx_join_lines 0
assert_eq "J joins lines 1-2 only" $'foo bar\nbaz' "$BUFFER"
sels_str; assert_eq "J shrinks selection without bleeding onto baz" "0:8@1" "$REPLY"

setup_buf $'foo\n   bar' 0
_hx_motion_select_all
_hx_join_lines 1
assert_eq "Alt-J joins with space" "foo bar" "$BUFFER"
sels_str; assert_eq "Alt-J selects inserted space" "3:4@1" "$REPLY"

setup_buf "abcde" 0
_hx_anc=(4); _hx_hed=(1); _hx_pri=1; _hx_normalize
_hx_transform_case upper
assert_eq "backward upper buf" "aBCDe" "$BUFFER"
sels_str; assert_eq "backward upper preserves orientation" "4:1@1" "$REPLY"

# Linewise p / P mid-line, last line, empty buffer, and inline R
setup_buf $'first\nsecond\nthird' 0
_hx_motion_extend_line
_hx_yank_selections 0 0
_hx_reset_single 8
_hx_paste_selections after 0
assert_eq "linewise p from middle of line 2 pastes below line 2" $'first\nsecond\nfirst\nthird' "$BUFFER"
sels_str; assert_eq "linewise p selects pasted line" "13:19@1" "$REPLY"

setup_buf $'first\nsecond\nthird' 0
_hx_motion_extend_line
_hx_yank_selections 0 0
_hx_reset_single 8
_hx_paste_selections before 0
assert_eq "linewise P from middle of line 2 pastes above line 2" $'first\nfirst\nsecond\nthird' "$BUFFER"
sels_str; assert_eq "linewise P selects pasted line" "6:12@1" "$REPLY"

setup_buf $'first\nsecond' 0
_hx_motion_extend_line
_hx_yank_selections 0 0
_hx_reset_single 8
_hx_paste_selections after 0
assert_eq "linewise p on last line (no trailing nl) appends new line" $'first\nsecond\nfirst' "$BUFFER"
sels_str; assert_eq "linewise p on last line selects new line incl virtual EOL" "13:19@1" "$REPLY"

setup_buf "" 0
_hx_yank=($'hello\n')
_hx_paste_selections after 0
assert_eq "linewise p on empty buffer avoids leading blank line" "hello" "$BUFFER"
sels_str; assert_eq "linewise p on empty buffer selects line" "0:6@1" "$REPLY"

setup_buf $'first\nsecond' 0
_hx_motion_extend_line
_hx_yank_selections 0 0
_hx_reset_single 6
_hx_select_textobject inner w
_hx_paste_selections replace 0
assert_eq "R with linewise yank replaces inline" $'first\nfirst\n' "$BUFFER"

# > skips blank lines, < clamps cursor inside leading spaces, d at virtual EOL, o/O auto-indent
setup_buf $'a\n\nb' 0
_hx_motion_select_all
_hx_indent_lines indent
assert_eq "> skips empty line" $'  a\n\n  b' "$BUFFER"

setup_buf $'line1\n  abc' 7
_hx_indent_lines unindent
assert_eq "< unindents line 2" $'line1\nabc' "$BUFFER"
sels_str; assert_eq "< clamps cursor to line_start (not prev nl)" "6:7@1" "$REPLY"

setup_buf "foo" 3
_hx_yank=("keepme")
_hx_mode=select
_hx_delete_selections 1 0
assert_eq "d at virtual EOL preserves buffer" "foo" "$BUFFER"
assert_eq "d at virtual EOL preserves yank" "keepme" "${_hx_yank[1]}"
assert_eq "d at virtual EOL exits Select mode" "normal" "$_hx_mode"

setup_buf $'  line1\n    line2' 2
_hx_anc=(2 12); _hx_hed=(3 13); _hx_pri=2; _hx_normalize
_hx_open_line below
assert_eq "o auto-indents each line independently" $'  line1\n  \n    line2\n    ' "$BUFFER"
assert_eq "o positions mc cursors after indents" "10 25" "${_hx_ins_pos[*]}"
assert_eq "o preserves primary index" "2" "$_hx_pri"
_hx_exit_insert

setup_buf $'  line1\n    line2' 2
_hx_anc=(2 4 12); _hx_hed=(3 5 13); _hx_pri=2; _hx_normalize
_hx_open_line above
assert_eq "O auto-indents each line independently" $'  \n  line1\n    \n    line2' "$BUFFER"
assert_eq "O positions mc cursors after indents" "2 15" "${_hx_ins_pos[*]}"
assert_eq "O dedups _hx_pri accurately" "1" "$_hx_pri"
_hx_exit_insert

# Alt-s preserves blank lines, Alt-- merges selections
setup_buf $'a\n\nb' 0
_hx_motion_select_all
_hx_split_on_newlines
sels_str; assert_eq "Alt-s keeps blank line as 1-char sel" "0:1,2:3,3:4@1" "$REPLY"

setup_buf "foo bar baz" 0
_hx_anc=(0 11); _hx_hed=(3 8); _hx_pri=2; _hx_normalize
_hx_merge_selections
sels_str; assert_eq "Alt-- merges preserving primary backward orientation" "11:0@1" "$REPLY"

# s/S smart-case, K / Alt-K filtering, 0-width EOL preservation, backward preview
setup_buf "FOO bar foo" 0
_hx_motion_select_all
_hx_select_regex_apply "foo"
sels_str; assert_eq "s lowercase smart-case matches FOO and foo" "0:3,8:11@1" "$REPLY"

setup_buf "FOO bar foo" 0
_hx_motion_select_all
_hx_select_regex_apply "FOO"
sels_str; assert_eq "s uppercase smart-case matches only FOO" "0:3@1" "$REPLY"

setup_buf $'foo\nbar\nbaz' 0
_hx_motion_select_all
_hx_split_on_newlines
_hx_flip_selections
_hx_pri=2
_hx_filter_regex_apply keep "ba"
sels_str; assert_eq "K keeps backward matching selections and preserves primary" "7:4,11:8@1" "$REPLY"

# Minibuffer preview for K with backward selections and non-1 primary
setup_buf $'foo\nbar\nbaz' 0
_hx_motion_select_all
_hx_split_on_newlines
_hx_flip_selections
_hx_pri=3
_hx_mb_mode=keep
_hx_mb_orig_buf=$BUFFER
_hx_mb_p_off=0
_hx_mb_prompt_start=12
_hx_mb_prompt_end=18
_hx_mb_base_hl=()
ZLE_RECURSIVE=1
BUFFER="ba"
region_highlight=()
_hx_zle_line_pre_redraw
joined_hl="${(j:|:)region_highlight}"
[[ $joined_hl == *"P8 11 bg=#2d4f67 memo=zsh-helix"* && $joined_hl == *"P4 5 fg=#223249,bg=#7aa89f memo=zsh-helix"* ]] \
  && (( _t_pass += 1 )) \
  || { (( _t_fail += 1 )); print -ru2 -- "FAIL [K backward minibuffer preview]: $joined_hl"; }
ZLE_RECURSIVE=0
_hx_mb_mode=''

setup_buf $'foo\nbar' 0
_hx_anc=(0 4 7); _hx_hed=(3 7 8); _hx_pri=1; _hx_normalize
_hx_filter_regex_apply remove "foo"
sels_str; assert_eq "Alt-K removes foo and preserves virtual EOL sel" "4:7,7:8@1" "$REPLY"

if _hx_filter_regex_apply keep "zzz"; then
  (( _t_fail += 1 )); print -ru2 -- "FAIL [K 0-match should return 1]"
else
  (( _t_pass += 1 ))
fi
sels_str; assert_eq "K 0-match leaves selections intact" "4:7,7:8@1" "$REPLY"

# G, _, Alt-x
setup_buf $'line1\nline2\nline3' 0
_hx_goto_line 0
assert_eq "bare G is noop" "0" "$CURSOR"
_hx_count=2; _hx_goto_line 0
assert_eq "2G jumps to line 2" "6" "$CURSOR"

setup_buf "  foo  " 0
_hx_anc=(7); _hx_hed=(0); _hx_pri=1; _hx_normalize
_hx_trim_selections
sels_str; assert_eq "_ trims whitespace preserving backward orientation" "5:2@1" "$REPLY"

setup_buf $'first\nsecond\nthird' 0
_hx_anc=(2); _hx_hed=(15); _hx_pri=1; _hx_normalize
_hx_motion_shrink_to_line_bounds
sels_str; assert_eq "Alt-x shrinks partial leading/trailing lines" "6:13@1" "$REPLY"

setup_buf $'aaa\nbbb\ncccc' 0
_hx_anc=(1); _hx_hed=(12); _hx_pri=1; _hx_normalize
_hx_motion_shrink_to_line_bounds
sels_str; assert_eq "Alt-x keeps full last line without trailing nl" "4:12@1" "$REPLY"

setup_buf $'aaa\nbbbb' 0
_hx_anc=(1); _hx_hed=(6); _hx_pri=1; _hx_normalize
_hx_motion_shrink_to_line_bounds
sels_str; assert_eq "Alt-x collapses 2 partial adjacent lines" "4:5@1" "$REPLY"

setup_buf "hello" 0
_hx_anc=(1); _hx_hed=(3); _hx_pri=1; _hx_normalize
_hx_motion_shrink_to_line_bounds
sels_str; assert_eq "Alt-x on 1 partial line is noop" "1:3@1" "$REPLY"

# mim/mam/mdm/mrm (brackets only), mip/map, arbitrary delimiter mi/
setup_buf 'fn("hello")' 5
_hx_select_textobject inner m
sels_str; assert_eq "mim matches brackets only (skips quotes)" "3:10@1" "$REPLY"
_hx_select_textobject around m
sels_str; assert_eq "mam matches around closest brackets" "2:11@1" "$REPLY"

# E5: mim/mam/mdm/mrm on nested brackets match strictly enclosing outer pair
setup_buf "((abc))" 1
_hx_select_textobject inner m
sels_str; assert_eq "mim on inner ( selects enclosing outer inner" "1:6@1" "$REPLY"
setup_buf "((abc))" 1
_hx_select_textobject around m
sels_str; assert_eq "mam on inner ( selects outer pair" "0:7@1" "$REPLY"
setup_buf "((abc))" 1
_hx_surround_replace m '{'
assert_eq "mrm{ on inner ( replaces outer parens" '{(abc)}' "$BUFFER"
setup_buf "((abc))" 0
_hx_select_textobject inner m
sels_str; assert_eq "mim on outer ( is noop" "0:1@1" "$REPLY"
setup_buf "([abc])" 1
_hx_select_textobject inner m
sels_str; assert_eq "mim on [ inside () selects [abc]" "1:6@1" "$REPLY"

setup_buf '"hello"' 3
_hx_select_textobject inner m
sels_str; assert_eq "mim on quotes alone is noop" "3:4@1" "$REPLY"

setup_buf "(can't) 'foo'" 5
_hx_select_textobject inner m
sels_str; assert_eq "mim ignores apostrophe false positive" "1:6@1" "$REPLY"

setup_buf 'fn([hi])' 4
_hx_surround_replace m '{'
assert_eq "mrm{ replaces innermost [] with {}" 'fn({hi})' "$BUFFER"
_hx_surround_delete m
assert_eq "mdm deletes innermost {}" 'fn(hi)' "$BUFFER"

setup_buf 'plain text' 2
if _hx_surround_delete '('; then
  (( _t_fail += 1 )); print -ru2 -- "FAIL [md( miss should return 1]"
else
  (( _t_pass += 1 ))
fi

setup_buf $'a\nb\n\nc\nd' 0
_hx_select_textobject inner p
sels_str; assert_eq "mip selects paragraph" "0:4@1" "$REPLY"
_hx_reset_single 0
_hx_select_textobject around p
sels_str; assert_eq "map selects paragraph + blank line" "0:5@1" "$REPLY"

setup_buf '/usr/bin/env' 2
_hx_select_textobject inner '/'
sels_str; assert_eq "mi/ selects inner slash delimiter" "1:4@1" "$REPLY"
_hx_select_textobject around '/'
sels_str; assert_eq "ma/ selects around slash delimiter" "0:5@1" "$REPLY"
assert_eq "mi- binds cleanly" '"-" hx-textobj-inner' "$(bindkey -M hx-match-in -- '-')"

# Select-mode exit consistency & bracketed paste helper
setup_buf "foo" 0
_hx_mode=select; _hx_anc=(0); _hx_hed=(2); _hx_pri=1; _hx_normalize
_hx_w_upper_case
assert_eq "v + upper exits Select mode" "normal" "$_hx_mode"

setup_buf $'foo\nbar' 0
_hx_mode=select; _hx_anc=(0); _hx_hed=(2); _hx_pri=1; _hx_normalize
_hx_w_join_lines
assert_eq "v + J stays in Select mode" "select" "$_hx_mode"

setup_buf "ab cd" 0
_hx_anc=(0); _hx_hed=(2); _hx_pri=1; _hx_normalize
_hx_apply_bracketed_paste $'ZZ\r\nYY'
assert_eq "Normal bracketed paste normalizes CRLF and pastes before" $'ZZ\nYYab cd' "$BUFFER"
sels_str; assert_eq "Normal bracketed paste selects pasted text" "0:5@1" "$REPLY"

setup_buf "abcdef" 0
_hx_mode=select; _hx_anc=(0); _hx_hed=(3); _hx_pri=1; _hx_normalize
_hx_apply_bracketed_paste "ZZ"
assert_eq "Select bracketed paste inserts before cursor" "abZZcdef" "$BUFFER"
sels_str; assert_eq "Select bracketed paste extends selection" "0:5@1" "$REPLY"
assert_eq "Select bracketed paste exits Select mode" "normal" "$_hx_mode"

# C3 & M5: Select bracketed paste backward, 1-char, virtual EOL, mc, and single-cursor insert guard
setup_buf "abcdef" 0
_hx_mode=select; _hx_anc=(4); _hx_hed=(1); _hx_pri=1; _hx_normalize
_hx_apply_bracketed_paste "ZZ"
assert_eq "Select backward bracketed paste buf" "aZZbcdef" "$BUFFER"
sels_str; assert_eq "Select backward bracketed paste shifts both endpoints" "6:3@1" "$REPLY"

setup_buf "abcdef" 0
_hx_mode=select; _hx_anc=(0); _hx_hed=(1); _hx_pri=1; _hx_normalize
_hx_apply_bracketed_paste "ZZ"
sels_str; assert_eq "Select 1-char bracketed paste shifts both endpoints" "2:3@1" "$REPLY"

setup_buf "abcdef" 6
_hx_mode=select
_hx_apply_bracketed_paste "ZZ"
sels_str; assert_eq "Select virtual-EOL bracketed paste stays at virtual EOL" "8:9@1" "$REPLY"

setup_buf "abcdef" 0
_hx_mode=select; _hx_anc=(0 3); _hx_hed=(2 6); _hx_pri=1; _hx_normalize
_hx_apply_bracketed_paste "ZZ"
assert_eq "Select mc bracketed paste buf" "aZZbcdeZZf" "$BUFFER"
sels_str; assert_eq "Select mc bracketed paste extends both" "0:4,5:10@1" "$REPLY"

setup_buf "ab" 1
_hx_mode=insert; _hx_insert_mc=0; LBUFFER="a"; RBUFFER="b"
_hx_apply_bracketed_paste "ZZ"
assert_eq "single-cursor insert bracketed paste guard appends to LBUFFER" "aZZ" "$LBUFFER"

# C4: Anchored regexes (^ / $) in s and S, zero-width regexes, S/K/Alt-K smart-case & pri fallback
setup_buf $'aaa\naaa' 0
_hx_motion_select_all
_hx_select_regex_apply "^a"
sels_str; assert_eq "s ^a matches only line starts" "0:1,4:5@1" "$REPLY"

setup_buf $'aaa\naaa' 0
_hx_motion_select_all
_hx_select_regex_apply 'a$'
sels_str; assert_eq "s a$ matches only line ends" "2:3,6:7@1" "$REPLY"

setup_buf $'abab\nab' 0
_hx_motion_select_all
_hx_select_regex_apply '^a|b'
sels_str; assert_eq "s ^a|b disables ^ at off > 0 while matching |b" "0:1,1:2,3:4,5:6,6:7@1" "$REPLY"

setup_buf "aba" 0
_hx_motion_select_all
_hx_select_regex_apply '[^a]'
sels_str; assert_eq "s [^a] does not treat bracket ^ as anchor" "1:2@1" "$REPLY"

setup_buf "bab" 0
_hx_motion_select_all
_hx_select_regex_apply 'a*'
sels_str; assert_eq "s zero-width a* terminates cleanly" "1:2@1" "$REPLY"

setup_buf "foo bar" 0
_hx_motion_select_all
_hx_split_regex_apply '^[a-z]'
sels_str; assert_eq "S ^[a-z] splits only at start of line" "1:7@1" "$REPLY"

setup_buf "aXbxc" 0
_hx_motion_select_all
_hx_split_regex_apply "x"
sels_str; assert_eq "S lowercase smart-case splits on X and x" "0:1,2:3,4:5@1" "$REPLY"

setup_buf $'FOO\nbar\nBAZ' 0
_hx_motion_select_all
_hx_split_on_newlines
_hx_pri=2
_hx_filter_regex_apply keep "ba"
sels_str; assert_eq "K smart-case matches bar and BAZ" "4:7,8:11@1" "$REPLY"

setup_buf $'foo\nbar\nbaz' 0
_hx_motion_select_all
_hx_split_on_newlines
_hx_pri=1
_hx_filter_regex_apply remove "foo"
sels_str; assert_eq "Alt-K primary removal falls forward to next kept sel" "4:7,8:11@1" "$REPLY"
if _hx_filter_regex_apply remove "ba"; then
  (( _t_fail += 1 )); print -ru2 -- "FAIL [Alt-K 0-remaining should return 1]"
else
  (( _t_pass += 1 ))
fi
sels_str; assert_eq "Alt-K 0-remaining leaves selections intact" "4:7,8:11@1" "$REPLY"

# E1: Single-cursor a + Delete + Esc preserves selection
setup_buf "echo hello world" 5
_hx_select_textobject inner w
_hx_append_after
BUFFER="echo helloworld"; CURSOR=10; _hx_zle_line_pre_redraw
_hx_exit_insert
sels_str; assert_eq "a + Delete + Esc keeps hello selected" "5:10@1" "$REPLY"

# E2: Alt-x on single partial line starting at col 0 is noop; backward multiline shrinks
setup_buf $'first\nsecond' 0
_hx_anc=(0); _hx_hed=(5); _hx_pri=1; _hx_normalize
_hx_motion_shrink_to_line_bounds
sels_str; assert_eq "Alt-x on single partial line from col 0 is noop" "0:5@1" "$REPLY"
_hx_anc=(6); _hx_hed=(9); _hx_pri=1; _hx_normalize
_hx_motion_shrink_to_line_bounds
sels_str; assert_eq "Alt-x on line 2 partial from col 0 is noop" "6:9@1" "$REPLY"
setup_buf $'first\nsecond\nthird' 0
_hx_anc=(15); _hx_hed=(2); _hx_pri=1; _hx_normalize
_hx_motion_shrink_to_line_bounds
sels_str; assert_eq "Alt-x on backward multiline preserves backward orientation" "13:6@1" "$REPLY"

# E3: b/e on single space, w/e twice at EOF, W/E/B across newlines
setup_buf "foo bar" 3
_hx_motion_word_prev_start 0 0
sels_str; assert_eq "b from single space includes space" "4:0@1" "$REPLY"
setup_buf "foo bar" 3
_hx_motion_word_next_end 0 0
sels_str; assert_eq "e from single space includes space" "3:7@1" "$REPLY"
setup_buf "foo" 0
_hx_motion_word_next_start 0 0
_hx_motion_word_next_start 0 0
sels_str; assert_eq "w twice on final word advances to virtual EOL" "3:4@1" "$REPLY"
setup_buf "foo" 0
_hx_motion_word_next_end 0 0
_hx_motion_word_next_end 0 0
sels_str; assert_eq "e twice on final word advances to virtual EOL" "3:4@1" "$REPLY"
setup_buf $'foo.bar\n\nbaz.qux' 0
_hx_motion_word_next_start 1 0
_hx_motion_word_next_start 1 0
sels_str; assert_eq "W x2 across blank line selects baz.qux" "9:16@1" "$REPLY"
_hx_motion_word_prev_start 1 0
sels_str; assert_eq "B from end of baz.qux selects baz.qux" "16:9@1" "$REPLY"
_hx_motion_word_prev_start 1 0
sels_str; assert_eq "B x2 across blank line selects foo.bar" "7:0@1" "$REPLY"

# E4: J and Alt-J on blank / whitespace-only lines and trailing spaces
setup_buf $'foo\n\nbar' 0
_hx_motion_select_all
_hx_join_lines 0
assert_eq "%J on foo\\n\\nbar collapses to single space" "foo bar" "$BUFFER"
setup_buf $'foo\n   \n  bar' 0
_hx_motion_select_all
_hx_join_lines 1
assert_eq "%Alt-J on whitespace blank line collapses to single space" "foo bar" "$BUFFER"
sels_str; assert_eq "%Alt-J selects single space" "3:4@1" "$REPLY"
setup_buf $'foo\n\nbar' 0
_hx_join_lines 0
assert_eq "single-line J on blank next line deletes nl without space" $'foo\nbar' "$BUFFER"
setup_buf $'foo  \n  bar' 0
_hx_join_lines 0
assert_eq "single-line J preserves trailing spaces + join space" "foo   bar" "$BUFFER"

# E6: mip/map on blank line, trailing blank, and last paragraph
setup_buf $'a\n\nb' 2
_hx_select_textobject inner p
sels_str; assert_eq "mip on blank line jumps forward to next paragraph" "3:4@1" "$REPLY"
setup_buf $'a\n\nb' 2
_hx_select_textobject around p
sels_str; assert_eq "map on blank line selects next paragraph" "3:4@1" "$REPLY"
setup_buf $'a\n\nb' 3
_hx_select_textobject around p
sels_str; assert_eq "map on last paragraph omits preceding blank line" "3:4@1" "$REPLY"
setup_buf $'a\n\n' 2
_hx_select_textobject inner p
sels_str; assert_eq "mip on trailing blank selects preceding paragraph" "0:2@1" "$REPLY"

# E7: chained delimiters /usr/bin/env at bin, "a" b "c" at b, multiline quotes, mi\ / mi^
setup_buf '/usr/bin/env' 6
_hx_select_textobject inner '/'
sels_str; assert_eq "mi/ on chained /usr/bin/env selects bin" "5:8@1" "$REPLY"
setup_buf '"a" b "c"' 4
_hx_select_textobject inner '"'
sels_str; assert_eq "mi\" between quotes selects ' b '" "3:6@1" "$REPLY"
setup_buf $'echo "a\nb" end' 6
_hx_select_textobject inner '"'
sels_str; assert_eq "mi\" matches multiline quote" "6:9@1" "$REPLY"
assert_eq "mi\\ binds cleanly" '"\\\\" hx-textobj-inner' "$(bindkey -M hx-match-in -- '\\')"
assert_eq "mi^ binds cleanly" '"\^" hx-textobj-inner' "$(bindkey -M hx-match-in -- '\^')"

# E8: > skips whitespace-only lines; 2< strips 2 leading tabs
setup_buf $'a\n   \nb' 0
_hx_motion_select_all
_hx_indent_lines indent
assert_eq "> skips whitespace-only line" $'  a\n   \n  b' "$BUFFER"
setup_buf $'\t\tfoo' 0
_hx_count=2; _hx_indent_lines unindent
assert_eq "2< strips two leading tabs" "foo" "$BUFFER"

# M2, M3, M6: c at virtual EOL yank, linewise P on empty buffer, 2p/mc linewise, Alt-s primary
setup_buf "foo" 3
_hx_yank=("keepme")
_hx_delete_selections 1 1
assert_eq "c at virtual EOL preserves yank" "keepme" "${_hx_yank[1]}"
_hx_exit_insert

setup_buf "" 0
_hx_yank=($'hello\n')
_hx_paste_selections before 0
assert_eq "linewise P on empty buffer avoids trailing blank line" "hello" "$BUFFER"
sels_str; assert_eq "linewise P on empty buffer selects line" "0:6@1" "$REPLY"

setup_buf $'a\nb' 0
_hx_yank=($'x\n')
_hx_count=2; _hx_paste_selections after 0
assert_eq "2p linewise pastes two lines below" $'a\nx\nx\nb' "$BUFFER"

setup_buf $'a\nb\nc\nd' 0
_hx_anc=(0 4); _hx_hed=(3 7); _hx_pri=2; _hx_normalize
_hx_split_on_newlines
assert_eq "Alt-s preserves primary on cursor line in second group" "4" "$_hx_pri"

# Undo 200-entry eviction cap, gl/o/>/ms/r/~/Alt-)/paste undo, _hx_tx_active cleanliness
setup_buf "x" 0
local -i ui
for (( ui = 1; ui <= 205; ui++ )); do
  _hx_yank=("y")
  _hx_paste_selections after 0
done
assert_eq "undo stack caps at 200 entries" "200" "$#_hx_u_pre_buf"
assert_eq "tx_active clean after edits" "0" "$_hx_tx_active"

setup_buf "git status" 9
POSTDISPLAY=" --short"
_hx_goto_line_end 0
_hx_undo
assert_eq "gl autosuggest undo restores buffer" "git status" "$BUFFER"

setup_buf "hello" 0
_hx_motion_select_all
_hx_surround_add '"'
_hx_undo
assert_eq "ms\" undo restores buffer" "hello" "$BUFFER"
_hx_redo
assert_eq "ms\" redo reapplies quotes" '"hello"' "$BUFFER"

setup_buf "   " 0
_hx_motion_select_all
_hx_trim_selections
sels_str; assert_eq "_ on all-whitespace collapses to cursor" "3:4@1" "$REPLY"

setup_buf $'l1\nl2\nl3' 0
_hx_mode=select; _hx_count=99; _hx_goto_line 1
sels_str; assert_eq "99G in Select mode clamps to last line and extends" "0:7@1" "$REPLY"

# Additional Select-mode exit checks (y, p, P, R, >, < exit; Alt-J, u, U, Alt-) stay)
setup_buf "foo bar" 0
_hx_mode=select; _hx_anc=(0); _hx_hed=(3); _hx_pri=1; _hx_normalize
_hx_w_yank; assert_eq "v + y exits Select" "normal" "$_hx_mode"
_hx_mode=select; _hx_w_paste_after; assert_eq "v + p exits Select" "normal" "$_hx_mode"
_hx_mode=select; _hx_w_paste_before; assert_eq "v + P exits Select" "normal" "$_hx_mode"
_hx_mode=select; _hx_w_replace_yank; assert_eq "v + R exits Select" "normal" "$_hx_mode"
_hx_mode=select; _hx_w_indent; assert_eq "v + > exits Select" "normal" "$_hx_mode"
_hx_mode=select; _hx_w_unindent; assert_eq "v + < exits Select" "normal" "$_hx_mode"
_hx_mode=select; _hx_w_undo; assert_eq "v + u stays in Select" "select" "$_hx_mode"
_hx_mode=select; _hx_w_redo; assert_eq "v + U stays in Select" "select" "$_hx_mode"
setup_buf $'a\nb' 0
_hx_mode=select; _hx_motion_select_all
_hx_w_join_lines_space; assert_eq "v + Alt-J stays in Select" "select" "$_hx_mode"

print -- "unit tests: $_t_pass passed, $_t_fail failed"
(( _t_fail == 0 ))
