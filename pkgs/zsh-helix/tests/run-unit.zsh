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
  _hx_yank=()
  POSTDISPLAY=''
  _hx_reset_single $pos
}

# --- Core invariants: sort, merge overlapping, preserve adjacent ---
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

# --- Extend across anchor (v l h h l) ---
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

# --- Helix word motions: w, W, e, E, b, B ---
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

# --- Find / till (f, t, F, T, Alt-.) ---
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

# --- Multiline, sticky col, x, X, %, goto ---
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

# --- Selection collapse / flip / forward ---
setup_buf "abcdef" 0
_hx_anc=(5); _hx_hed=(1); _hx_normalize
_hx_flip_selections
sels_str; assert_eq "Alt-; flips backward to forward" "1:5@1" "$REPLY"
_hx_flip_selections
_hx_ensure_forward
sels_str; assert_eq "Alt-: ensures forward" "1:5@1" "$REPLY"
_hx_collapse_selection
sels_str; assert_eq "; collapses to cursor cell" "4:5@1" "$REPLY"

# --- Autosuggestions in Normal mode: l/gl accept at EOL, w does not ---
setup_buf "git status" 9
POSTDISPLAY=" --short"
_hx_motion_word_next_start 0 0
assert_eq "w does not swallow autosuggestion" "git status" "$BUFFER"
assert_eq "POSTDISPLAY intact after w" " --short" "$POSTDISPLAY"
_hx_motion_right 0
assert_eq "l at EOL accepts autosuggestion" "git status --short" "$BUFFER"
assert_eq "POSTDISPLAY cleared after l accept" "" "$POSTDISPLAY"

# --- Bracket matching & text objects ---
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

# --- Surround add / delete / replace ---
setup_buf "echo hello world" 5
_hx_select_textobject inner 'w'
_hx_surround_add '"'
assert_eq "ms\" wraps word" 'echo "hello" world' "$BUFFER"
_hx_surround_replace '"' '('
assert_eq "mr\"( replaces surround" 'echo (hello) world' "$BUFFER"
_hx_surround_delete '('
assert_eq "md( deletes surround" 'echo hello world' "$BUFFER"

# --- Editing: yank, Y (joined), paste, replace, case, join, indent ---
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

# --- Multi-cursor: C, Alt-C, s, S, Alt-s, ,, Alt-,, (), Alt-() ---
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

# --- Highlight layering & native ZLE fallback when ZSH_HELIX_STYLE_* unset ---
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
# Invalid partial regex during typing does not error
BUFFER="[a-z"
_hx_zle_line_pre_redraw
(( _t_pass += 1 ))
ZLE_RECURSIVE=0
_hx_mb_mode=''

# --- gw (goto_word): word detection, cursor skip, proximity sorting, overlay & jump ---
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

print -- "unit tests: $_t_pass passed, $_t_fail failed"
(( _t_fail == 0 ))
