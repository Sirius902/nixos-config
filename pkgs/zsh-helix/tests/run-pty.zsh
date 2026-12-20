#!/usr/bin/env zsh
# End-to-end interactive zpty integration tests with pure-prompt,
# zsh-syntax-highlighting, zsh-autosuggestions, and simulated Ghostty deferred init.
set -euo pipefail

plugin_dir=${1:?usage: run-pty.zsh <plugin-dir> <pure-fpath> <syntax-hl> <autosuggest>}
pure_fpath=$2
syntax_hl=$3
autosuggest=$4

zmodload zsh/zpty

typeset -gi _t_pass=0 _t_fail=0

assert_eq() {
  local name=$1 expected=$2 actual=$3
  if [[ $actual == $expected ]]; then
    (( _t_pass += 1 ))
  else
    (( _t_fail += 1 ))
    print -ru2 -- "FAIL [$name]: expected ${(qqq)expected}, got ${(qqq)actual}"
  fi
}

assert_contains() {
  local name=$1 needle=$2 haystack=$3
  if [[ $haystack == *"$needle"* ]]; then
    (( _t_pass += 1 ))
  else
    (( _t_fail += 1 ))
    print -ru2 -- "FAIL [$name]: expected substring ${(qqq)needle} in ${(qqq)haystack}"
  fi
}

tmpdir=$(mktemp -d)
trap 'zpty -d hxtest 2>/dev/null || true; rm -rf "$tmpdir"' EXIT

cat > "$tmpdir/.zsh_history" <<'HIST'
echo first alpha
echo middle beta
echo last alpha
HIST

cat > "$tmpdir/.zshrc" <<EOF
HISTFILE=${(q)tmpdir}/.zsh_history
HISTSIZE=100
SAVEHIST=100
PROMPT_PURE_GIT_PULL=0
zstyle ':prompt:pure:git' show no
zstyle ':prompt:pure:title' show no

source ${(q)autosuggest}

fpath=(${(q)pure_fpath} \$fpath)
autoload -Uz promptinit && promptinit
prompt pure

# Simulate Ghostty's deferred first-precmd hook that resets non-vicmd keymaps to bar.
GHOSTTY_SHELL_FEATURES='cursor:steady'
_ghostty_zle_keymap_select() {
  case \${KEYMAP-} in
    vicmd|visual) print -rn -- \$'\e[2 q' ;;
    *)            print -rn -- \$'\e[6 q' ;;
  esac
}
_ghostty_deferred_init() {
  add-zle-hook-widget zle-keymap-select _ghostty_zle_keymap_select
  precmd_functions=(\${precmd_functions:#_ghostty_deferred_init})
}
autoload -Uz add-zsh-hook
add-zsh-hook precmd _ghostty_deferred_init

source ${(q)syntax_hl}
ZSH_HIGHLIGHT_HIGHLIGHTERS=(main)

ZSH_HELIX_STYLE_SELECTION='bg=#2d4f67'
ZSH_HELIX_STYLE_PRIMARY_SELECTION='bg=#2d4f67'
ZSH_HELIX_STYLE_SECONDARY_CURSOR='fg=#223249,bg=#7aa89f'
ZSH_HELIX_STYLE_JUMP_LABEL='fg=#ff5d62,bold'
source ${(q)plugin_dir}/zsh-helix.plugin.zsh

# Inspection widget writing live ZLE state into a scratch file for exact assertions.
_test_dump() {
  {
    print -r -- "KEYMAP=\$KEYMAP"
    print -r -- "MODE=\$_hx_mode"
    print -r -- "CURSOR=\$CURSOR"
    print -r -- "BUFFER=\${BUFFER//\$'\n'/\\\\n}"
    print -r -- "PURE=\${prompt_pure_state[prompt]-}"
    print -r -- "SELS=\${_hx_anc[*]}|\${_hx_hed[*]}|\$_hx_pri"
    print -r -- "HL=\${(j:;;:)region_highlight}"
  } > ${(q)tmpdir}/state.txt
}
zle -N _test_dump
bindkey -M viins        '^_' _test_dump
bindkey -M hx-normal    '^_' _test_dump
bindkey -M hx-select    '^_' _test_dump
bindkey -M hx-minibuffer '^_' _test_dump
bindkey -M vicmd        '^_' _test_dump
EOF

zpty -b hxtest "ZDOTDIR=${(q)tmpdir} TERM=xterm-256color zsh -i"

drain() {
  local chunk='' out=''
  sleep ${1:-0.25}
  while zpty -r -t hxtest chunk; do
    out+=$chunk
  done
  REPLY=$out
}

read_state() {
  rm -f "$tmpdir/state.txt"
  zpty -w -n hxtest $'\x1f'
  local -i tries=0
  while [[ ! -s "$tmpdir/state.txt" && $tries -lt 40 ]]; do
    sleep 0.05
    (( tries += 1 ))
  done
  typeset -gA ST=()
  local line k v
  while IFS= read -r line; do
    k=${line%%=*}
    v=${line#*=}
    ST[$k]=$v
  done < "$tmpdir/state.txt"
}

drain 0.6

# 1. Starts in Insert mode, types text, Esc enters hx-normal with block cursor & Pure ❮
zpty -w -n hxtest "echo hello"
drain 0.2
read_state
assert_eq "starts in Insert (viins)" "viins" "${ST[KEYMAP]-}"
assert_eq "typed buffer" "echo hello" "${ST[BUFFER]-}"
assert_eq "Pure insert glyph" "❯" "${ST[PURE]-}"

zpty -w -n hxtest $'\e'
drain 0.25
esc_out=$REPLY
read_state
assert_eq "Esc enters hx-normal" "hx-normal" "${ST[KEYMAP]-}"
assert_eq "Pure normal glyph" "❮" "${ST[PURE]-}"
# Ghostty writes \e[6 q first, then zsh-helix anchored hook writes \e[2 q last.
assert_contains "cursor block overrides Ghostty" $'\e[2 q' "$esc_out"
# Ensure \e[2 q appears AFTER any \e[6 q from Ghostty.
local tail_after_block=${esc_out##*$'\e[2 q'}
[[ $tail_after_block != *$'\e[6 q'* ]] \
  && (( _t_pass += 1 )) \
  || { (( _t_fail += 1 )); print -ru2 -- "FAIL [Ghostty did not clobber block cursor]"; }

# 2. EOL cursor (CURSOR == $#BUFFER) works in hx-normal without vicmd clamping
zpty -w -n hxtest "l"
drain 0.15
read_state
assert_eq "CURSOR reaches virtual EOL (10)" "10" "${ST[CURSOR]-}"

# 3. Select mode (v) sets underline cursor and layers memo=zsh-helix after syntax-highlighting
zpty -w -n hxtest "ghvw"
drain 0.25
sel_out=$REPLY
read_state
assert_eq "v enters hx-select" "hx-select" "${ST[KEYMAP]-}"
assert_contains "select mode underline cursor" $'\e[4 q' "$sel_out"
assert_contains "syntax highlight present" "memo=zsh-syntax-highlighting" "${ST[HL]-}"
assert_contains "helix selection highlight present" "memo=zsh-helix" "${ST[HL]-}"

# Verify memo=zsh-helix comes AFTER memo=zsh-syntax-highlighting
local hl_str=${ST[HL]-}
local before_hx=${hl_str%%memo=zsh-helix*}
assert_contains "helix highlight layered after syntax highlight" "memo=zsh-syntax-highlighting" "$before_hx"

# 4. Prefix cancel: g + z returns cleanly to hx-normal
zpty -w -n hxtest $'\e'"gz"
drain 0.2
read_state
assert_eq "g+invalid cancels back to hx-normal" "hx-normal" "${ST[KEYMAP]-}"

# 5. Surround & text object end-to-end: echo hello -> echo "hello" -> echo (hello) -> echo hello
zpty -w -n hxtest "glmiwms\"mr\"(md("
drain 0.3
read_state
assert_eq "miw ms\" mr\"( md( round-trip" "echo hello" "${ST[BUFFER]-}"

# 6. Multi-cursor via real minibuffer `s`, `c`, typing, Backspace, Esc, and atomic `u` undo!
zpty -w -n hxtest $'\C-c'
drain 0.2
zpty -w -n hxtest "echo foo bar foo baz"$'\e'"%sfoo"$'\r'"cquxx"$'\x7f'$'\e'
drain 0.4
read_state
assert_eq "mc s+c+type+bs edits all matches" "echo qux bar qux baz" "${ST[BUFFER]-}"
assert_eq "mc stays in hx-normal" "hx-normal" "${ST[KEYMAP]-}"

zpty -w -n hxtest "u"
drain 0.25
read_state
assert_eq "atomic u undoes entire mc edit" "echo foo bar foo baz" "${ST[BUFFER]-}"

zpty -w -n hxtest "U"
drain 0.25
read_state
assert_eq "atomic U redoes entire mc edit" "echo qux bar qux baz" "${ST[BUFFER]-}"

# 7. Native history search: /alpha<CR>, n, and cancel with Ctrl+G
zpty -w -n hxtest "/alpha"$'\r'
drain 0.25
read_state
assert_eq "/alpha finds last alpha" "echo last alpha" "${ST[BUFFER]-}"
assert_eq "/alpha returns to hx-normal" "hx-normal" "${ST[KEYMAP]-}"

zpty -w -n hxtest "n"
drain 0.2
read_state
assert_eq "n finds earlier alpha" "echo first alpha" "${ST[BUFFER]-}"

zpty -w -n hxtest "/beta"
drain 0.15
zpty -w -n hxtest $'\e'
drain 0.25
read_state
assert_eq "cancelling / with Esc returns to hx-normal (not vicmd)" "hx-normal" "${ST[KEYMAP]-}"
assert_eq "cancelling / with Esc preserves current buffer" "echo first alpha" "${ST[BUFFER]-}"

# 8. Ctrl+C starts a clean Insert prompt; k steps history in Normal, stays in-buffer in Select
zpty -w -n hxtest $'\C-c'
drain 0.3
read_state
assert_eq "Ctrl+C resets to fresh Insert prompt" "viins" "${ST[KEYMAP]-}"

# 9. Ctrl+R incremental history search from Normal mode (at bottom of history)
zpty -w -n hxtest $'\e'
drain 0.15
zpty -w -n hxtest $'\C-r'"middle"
drain 0.2
zpty -w -n hxtest $'\e'
drain 0.25
read_state
assert_eq "Ctrl+R finds matching history entry" "echo middle beta" "${ST[BUFFER]-}"
assert_eq "Ctrl+R from Normal returns to hx-normal" "hx-normal" "${ST[KEYMAP]-}"

zpty -w -n hxtest $'\C-c'
drain 0.3
zpty -w -n hxtest $'\e'
drain 0.15
zpty -w -n hxtest "k"
drain 0.25
read_state
assert_eq "k at single-line Normal steps into history" "echo last alpha" "${ST[BUFFER]-}"
assert_eq "k history step stays in hx-normal" "hx-normal" "${ST[KEYMAP]-}"

zpty -w -n hxtest "vk"
drain 0.2
read_state
assert_eq "k in Select mode stays in buffer (does not wipe via history)" "echo last alpha" "${ST[BUFFER]-}"
assert_eq "k in Select mode stays hx-select" "hx-select" "${ST[KEYMAP]-}"

# 10. Live preview while typing inside s (before Enter) & clean Esc cancel
zpty -w -n hxtest $'\C-c'
drain 0.3
zpty -w -n hxtest "ggggg"
drain 0.15
zpty -w -n hxtest $'\e'
drain 0.15
zpty -w -n hxtest "%sg"
drain 0.25
read_state
assert_eq "inside hx-minibuffer before Enter" "hx-minibuffer" "${ST[KEYMAP]-}"
assert_contains "live preview highlights 1st g before Enter" "P0 1 bg=#2d4f67 memo=zsh-helix" "${ST[HL]-}"
assert_contains "live preview highlights 5th g before Enter" "P4 5 fg=#223249,bg=#7aa89f memo=zsh-helix" "${ST[HL]-}"
# Typing another g narrows live preview to 2 gg matches (0..2 and 2..4)
zpty -w -n hxtest "g"
drain 0.2
read_state
assert_contains "live preview updates to gg match 1" "P0 2 bg=#2d4f67 memo=zsh-helix" "${ST[HL]-}"
assert_contains "live preview updates to gg match 2" "P2 4 bg=#2d4f67 memo=zsh-helix" "${ST[HL]-}"
# Esc cancels minibuffer cleanly without mutating buffer
zpty -w -n hxtest $'\e'
drain 0.2
read_state
assert_eq "Esc from minibuffer returns to hx-normal" "hx-normal" "${ST[KEYMAP]-}"
assert_eq "Esc from minibuffer preserves buffer" "ggggg" "${ST[BUFFER]-}"

# 11. Shift+Enter / Ctrl+Enter in Normal mode are swallowed cleanly (stock Helix noop, no '~'/'u' leak)
zpty -w -n hxtest $'\C-c'
drain 0.3
zpty -w -n hxtest "hello"
drain 0.15
zpty -w -n hxtest $'\e'
drain 0.15
zpty -w -n hxtest $'\e[27;2;13~'$'\e[13;2u'$'\e[27;5;13~'
drain 0.25
read_state
assert_eq "modified Enter in Normal stays in hx-normal" "hx-normal" "${ST[KEYMAP]-}"
assert_eq "modified Enter in Normal does not toggle case or undo" "hello" "${ST[BUFFER]-}"

# Shift+Enter and Ctrl+Enter in Insert mode insert literal newlines
zpty -w -n hxtest "a"$'\e[27;2;13~'"world"$'\e[13;5u'"!"
drain 0.25
read_state
assert_eq "Shift+Enter and Ctrl+Enter in Insert add newlines" 'hello\nworld\n!' "${ST[BUFFER]-}"

# 12. t<Enter> in Normal mode searches for virtual trailing newline and selects to EOL
zpty -w -n hxtest $'\C-c'
drain 0.3
zpty -w -n hxtest "echo hello world"
drain 0.15
zpty -w -n hxtest $'\e'
drain 0.15
zpty -w -n hxtest "ghwt"$'\r'
drain 0.25
read_state
assert_eq "t<Enter> selects from cursor to end of line" "4|16|1" "${ST[SELS]-}"
zpty -w -n hxtest "d"
drain 0.2
read_state
assert_eq "t<Enter> then d deletes to end of line" "echo" "${ST[BUFFER]-}"

# 13. gw (goto_word): Normal full-word select, Kanagawa ANSI render, Select fwd/bwd, multiline,
#     30-word b* jump, immediate invalid-key/Esc cancel, 0-word exit, undo/redo, autosuggestions.
zpty -w -n hxtest $'\C-c'
drain 0.3
zpty -w -n hxtest "alpha beta gamma delta"
drain 0.15
zpty -w -n hxtest $'\e'"gh"
drain 0.15
zpty -w -n hxtest "gw"
drain 0.2
gw_out=$REPLY
# Labels aa/ab/ac rendered in Kanagawa peachRed (#ff5d62 = 255;93;98) + bold
assert_contains "gw renders truecolor jump label" $'\e[38;2;255;93;98m' "$gw_out"
# Complete label ab -> gamma [11, 16)
zpty -w -n hxtest "ab"
drain 0.2
read_state
assert_eq "gw normal selects full target word gamma" "11|16|1" "${ST[SELS]-}"
assert_eq "gw normal returns to hx-normal" "hx-normal" "${ST[KEYMAP]-}"
assert_eq "gw restores original buffer cleanly" "alpha beta gamma delta" "${ST[BUFFER]-}"
zpty -w -n hxtest "d"
drain 0.2
read_state
assert_eq "gw normal then d deletes exact word" "alpha beta  delta" "${ST[BUFFER]-}"

# Undo/redo preservation across gw: u restores gamma, gw jumps to beta, U still redoes d!
zpty -w -n hxtest "u"
drain 0.2
read_state
assert_eq "u restores buffer before gw redo check" "alpha beta gamma delta" "${ST[BUFFER]-}"
zpty -w -n hxtest "ghgwaa"
drain 0.25
read_state
assert_eq "gw jump after undo selects beta" "6|10|1" "${ST[SELS]-}"
zpty -w -n hxtest "U"
drain 0.2
read_state
assert_eq "U after gw still redoes prior edit" "alpha beta  delta" "${ST[BUFFER]-}"

# Select mode forward & backward gw stays in hx-select
zpty -w -n hxtest $'\C-c'
drain 0.3
zpty -w -n hxtest "alpha beta gamma delta"
drain 0.15
zpty -w -n hxtest $'\e'"ghvgwab"
drain 0.25
read_state
assert_eq "gw select forward extends to end of gamma" "0|16|1" "${ST[SELS]-}"
assert_eq "gw select forward stays in hx-select" "hx-select" "${ST[KEYMAP]-}"
zpty -w -n hxtest $'\e'"glvgwab"
drain 0.25
read_state
assert_eq "gw select backward extends to start of beta" "22|6|1" "${ST[SELS]-}"
assert_eq "gw select backward stays in hx-select" "hx-select" "${ST[KEYMAP]-}"

# Invalid 1st char cancels immediately so following d deletes char at cursor; invalid 2nd & Esc also cancel cleanly
zpty -w -n hxtest $'\e'"ghgwzd"
drain 0.25
read_state
assert_eq "gw invalid 1st char cancels immediately" "lpha beta gamma delta" "${ST[BUFFER]-}"
assert_eq "gw invalid 1st char returns to hx-normal" "hx-normal" "${ST[KEYMAP]-}"
zpty -w -n hxtest "ugwaz"
drain 0.25
read_state
assert_eq "gw invalid 2nd char cancels without moving" "0|1|1" "${ST[SELS]-}"
assert_eq "gw invalid 2nd char preserves buffer" "alpha beta gamma delta" "${ST[BUFFER]-}"
zpty -w -n hxtest "gwa"$'\e'
drain 0.2
read_state
assert_eq "gw Esc after 1st char cancels cleanly" "hx-normal" "${ST[KEYMAP]-}"
assert_eq "gw Esc preserves cursor" "0" "${ST[CURSOR]-}"

# 0 jumpable words exits immediately without blocking
zpty -w -n hxtest $'\C-c'
drain 0.3
zpty -w -n hxtest "a b c"
drain 0.15
zpty -w -n hxtest $'\e'"ghgwd"
drain 0.25
read_state
assert_eq "gw with 0 valid words exits immediately" " b c" "${ST[BUFFER]-}"

# Multiline buffer gw jumps across lines
zpty -w -n hxtest $'\C-c'
drain 0.3
zpty -w -n hxtest "one two"$'\e[27;2;13~'"three four"
drain 0.2
zpty -w -n hxtest $'\e'"gggwab"
drain 0.25
read_state
assert_eq "gw multiline jumps to line 2 word three" "8|13|1" "${ST[SELS]-}"
assert_eq "gw multiline preserves buffer verbatim" 'one two\nthree four' "${ST[BUFFER]-}"

# 30-word buffer: Esc lands on w30 (skipped), so 29 words remain and w01 gets bc.
zpty -w -n hxtest $'\C-c'
drain 0.3
local -a w30_pty=()
local -i pi
for (( pi = 1; pi <= 30; pi++ )); do
  w30_pty+=("w${(l:2::0:)pi}")
done
zpty -w -n hxtest "${(j: :)w30_pty}"
drain 0.25
zpty -w -n hxtest $'\e'"gwbc"
drain 0.25
read_state
assert_eq "gw 30-word b* jump selects w01" "0|3|1" "${ST[SELS]-}"

# Active zsh-autosuggestions ghost text does not corrupt gw or buffer
zpty -w -n hxtest $'\C-c'
drain 0.3
zpty -w -n hxtest "echo first"
drain 0.25
zpty -w -n hxtest $'\e'"ghgwaa"
drain 0.25
read_state
assert_eq "gw with active autosuggestion selects first" "5|10|1" "${ST[SELS]-}"
assert_eq "gw with active autosuggestion preserves buffer" "echo first" "${ST[BUFFER]-}"

zpty -d hxtest

print -- "pty tests: $_t_pass passed, $_t_fail failed"
(( _t_fail == 0 ))
