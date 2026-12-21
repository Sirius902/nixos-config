#!/usr/bin/env zsh
# End-to-end interactive zpty integration tests with pure-prompt,
# zsh-syntax-highlighting, zsh-autosuggestions, and simulated Ghostty deferred init.
set -euo pipefail

plugin_dir=${1:?usage: run-pty.zsh <plugin-dir> <pure-fpath> <syntax-hl> <autosuggest>}
pure_fpath=$2
syntax_hl=$3
autosuggest=$4

zmodload zsh/datetime
zmodload zsh/parameter
zmodload zsh/zpty
zmodload zsh/zselect

typeset -gi _t_pass=0 _t_fail=0
typeset -g  _pty_recent=''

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
  local payload="KEYMAP=\$KEYMAP
MODE=\$_hx_mode
CURSOR=\$CURSOR
BUFFER=\${BUFFER//\$'\n'/\\\\n}
PURE=\${prompt_pure_state[prompt]-}
SELS=\${_hx_anc[*]}|\${_hx_hed[*]}|\$_hx_pri
HL=\${(j:;;:)region_highlight}"
  print -r -- "\$payload" > ${(q)tmpdir}/state.txt
}
zle -N _test_dump
bindkey -M viins         '^_' _test_dump
bindkey -M hx-normal     '^_' _test_dump
bindkey -M hx-select     '^_' _test_dump
bindkey -M hx-insert-mc  '^_' _test_dump
bindkey -M hx-minibuffer '^_' _test_dump
bindkey -M vicmd         '^_' _test_dump
EOF

# Isolate from host /etc/zsh* so global rc hooks (e.g. nix-darwin compinit) cannot stall startup.
zpty -b hxtest "HOME=${(q)tmpdir} ZDOTDIR=${(q)tmpdir} TERM=xterm-256color __ETC_ZSHENV_SOURCED=1 __ETC_ZSHRC_SOURCED=1 NOSYSZSHRC=1 zsh -d -i"

_record_pty_output() {
  _pty_recent+=$1
  if (( $#_pty_recent > 2048 )); then
    _pty_recent=${_pty_recent[-2048,-1]}
  fi
}

# Pump the PTY continuously while waiting: BSD/Darwin TCSADRAIN blocks the child until the master drains output.
drain() {
  local chunk='' out=''
  local -F min_wait=${1:-0.25}
  local -F start=$EPOCHREALTIME
  local -F deadline=$(( start + min_wait ))
  local -F max_deadline=$(( start + min_wait + 3.0 ))
  local -i idle=0 got=0
  while true; do
    got=0
    while zpty -r -t hxtest chunk; do
      out+=$chunk
      got=1
    done
    if (( got )); then
      idle=0
    else
      (( idle += 1 ))
    fi
    if (( EPOCHREALTIME >= max_deadline )) || (( EPOCHREALTIME >= deadline && idle >= 2 )); then
      break
    fi
    if ! zpty -t hxtest; then
      break
    fi
    zselect -t 1 || true
  done
  _record_pty_output "$out"
  REPLY=$out
}

wait_prompt() {
  local step=${1:-${funcfiletrace[1]-unknown}}
  local chunk='' out=''
  local -F deadline=$(( EPOCHREALTIME + 5.0 ))
  local -i seen=0 idle=0 got=0
  while (( EPOCHREALTIME < deadline )); do
    got=0
    while zpty -r -t hxtest chunk; do
      out+=$chunk
      got=1
    done
    if (( ! seen )) && [[ $out == *$'\e[?2004h'* ]]; then
      seen=1
    fi
    if (( seen )); then
      if (( got )); then
        idle=0
      else
        (( idle += 1 ))
        if (( idle >= 2 )); then
          _record_pty_output "$out"
          REPLY=$out
          return 0
        fi
      fi
    fi
    if ! zpty -t hxtest; then
      break
    fi
    zselect -t 1 || true
  done
  _record_pty_output "$out"
  local alive=no
  if zpty -t hxtest; then
    alive=yes
  fi
  print -ru2 -- "ERROR [wait_prompt at $step]: timed out waiting for ZLE prompt (child alive=$alive, passed=$_t_pass, failed=$_t_fail)"
  print -ru2 -- "Recent PTY output: ${(q+)_pty_recent}"
  return 1
}

reset_prompt() {
  local step=${1:-${funcfiletrace[1]-unknown}}
  local chunk=''
  while zpty -r -t hxtest chunk; do
    _record_pty_output "$chunk"
  done
  if zpty -t hxtest; then
    zpty -w -n hxtest $'\C-c' || true
  fi
  wait_prompt "$step"
}

read_state() {
  local step=${1:-${funcfiletrace[1]-unknown}}
  local chunk=''
  rm -f "$tmpdir/state.txt"
  if zpty -t hxtest; then
    zpty -w -n hxtest $'\x1f' || true
  fi
  local -F deadline=$(( EPOCHREALTIME + 3.0 ))
  local -i tries=0
  while [[ ! -s "$tmpdir/state.txt" ]] && (( EPOCHREALTIME < deadline )); do
    while zpty -r -t hxtest chunk; do
      _record_pty_output "$chunk"
    done
    if ! zpty -t hxtest; then
      break
    fi
    zselect -t 1 || true
    (( tries += 1 ))
  done
  if [[ ! -s "$tmpdir/state.txt" ]]; then
    local alive=no
    if zpty -t hxtest; then
      alive=yes
    fi
    while zpty -r -t hxtest chunk; do
      _record_pty_output "$chunk"
    done
    print -ru2 -- "ERROR [read_state at $step]: timed out waiting for state.txt after $tries polls (child alive=$alive, passed=$_t_pass, failed=$_t_fail)"
    print -ru2 -- "Recent PTY output: ${(q+)_pty_recent}"
    return 1
  fi
  typeset -gA ST=()
  local line k v
  while IFS= read -r line; do
    k=${line%%=*}
    v=${line#*=}
    ST[$k]=$v
  done < "$tmpdir/state.txt"
  while zpty -r -t hxtest chunk; do
    _record_pty_output "$chunk"
  done
}

wait_prompt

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

# 2. EOL cursor (CURSOR == $#BUFFER) works in hx-normal (stock Helix Esc stays at virtual EOL)
assert_eq "Esc lands on virtual EOL (10)" "10" "${ST[CURSOR]-}"
zpty -w -n hxtest "hl"
drain 0.15
read_state
assert_eq "h then l returns to virtual EOL (10)" "10" "${ST[CURSOR]-}"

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
reset_prompt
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
reset_prompt
read_state
assert_eq "Ctrl+C resets to fresh Insert prompt" "viins" "${ST[KEYMAP]-}"

# 9. Ctrl+R incremental history search from Normal mode (at bottom of history)
zpty -w -n hxtest $'\e'
drain 0.25
zpty -w -n hxtest $'\C-r'"middle"
drain 0.2
zpty -w -n hxtest $'\e'
drain 0.25
read_state
assert_eq "Ctrl+R finds matching history entry" "echo middle beta" "${ST[BUFFER]-}"
assert_eq "Ctrl+R from Normal returns to hx-normal" "hx-normal" "${ST[KEYMAP]-}"

reset_prompt
zpty -w -n hxtest $'\e'
drain 0.25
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
reset_prompt
zpty -w -n hxtest "ggggg"
drain 0.15
zpty -w -n hxtest $'\e'
drain 0.25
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
reset_prompt
zpty -w -n hxtest "hello"
drain 0.15
zpty -w -n hxtest $'\e'
drain 0.25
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
reset_prompt
zpty -w -n hxtest "echo hello world"
drain 0.15
zpty -w -n hxtest $'\e'
drain 0.25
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
reset_prompt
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
reset_prompt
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
reset_prompt
zpty -w -n hxtest "a b c"
drain 0.15
zpty -w -n hxtest $'\e'"ghgwd"
drain 0.25
read_state
assert_eq "gw with 0 valid words exits immediately" " b c" "${ST[BUFFER]-}"

# Multiline buffer gw jumps across lines
reset_prompt
zpty -w -n hxtest "one two"$'\e[27;2;13~'"three four"
drain 0.2
zpty -w -n hxtest $'\e'"gggwab"
drain 0.25
read_state
assert_eq "gw multiline jumps to line 2 word three" "8|13|1" "${ST[SELS]-}"
assert_eq "gw multiline preserves buffer verbatim" 'one two\nthree four' "${ST[BUFFER]-}"

# 13b. 30-word buffer: stock Helix Esc lands at virtual EOL (119), so all 30 words get labels and w01 gets bd.
reset_prompt
local -a w30_pty=()
local -i pi
for (( pi = 1; pi <= 30; pi++ )); do
  w30_pty+=("w${(l:2::0:)pi}")
done
zpty -w -n hxtest "${(j: :)w30_pty}"
drain 0.25
zpty -w -n hxtest $'\e'"gwbd"
drain 0.25
read_state
assert_eq "gw 30-word b* jump selects w01" "0|3|1" "${ST[SELS]-}"

# Active zsh-autosuggestions ghost text does not corrupt gw or buffer
reset_prompt
zpty -w -n hxtest "echo first"
drain 0.25
zpty -w -n hxtest $'\e'"ghgwaa"
drain 0.25
read_state
assert_eq "gw with active autosuggestion selects first" "5|10|1" "${ST[SELS]-}"
assert_eq "gw with active autosuggestion preserves buffer" "echo first" "${ST[BUFFER]-}"

# 14. Exact reported reproduction: chickennugget<Ctrl+Enter>zellij<Esc>BykeRu
reset_prompt
zpty -w -n hxtest "chickennugget"$'\e[13;5u'"zellij"$'\e'
drain 0.2
zpty -w -n hxtest "BykeR"
drain 0.2
r_out=$REPLY
read_state
assert_eq "BykeR replaces chickennugget with zellij" 'zellij\nzellij' "${ST[BUFFER]-}"
assert_eq "BykeR selects zellij" "0|6|1" "${ST[SELS]-}"
[[ $r_out != *$'\a'* ]] \
  && (( _t_pass += 1 )) \
  || { (( _t_fail += 1 )); print -ru2 -- "FAIL [BykeR emitted ^G bell]"; }

zpty -w -n hxtest "u"
drain 0.2
read_state
assert_eq "BykeRu restores chickennugget buffer" 'chickennugget\nzellij' "${ST[BUFFER]-}"
assert_eq "BykeRu restores full chickennugget selection" "0|13|1" "${ST[SELS]-}"
assert_eq "BykeRu restores CURSOR on t" "12" "${ST[CURSOR]-}"
assert_contains "BykeRu highlights full chickennugget span" "0 13 bg=#2d4f67 memo=zsh-helix" "${ST[HL]-}"

zpty -w -n hxtest "U"
drain 0.2
read_state
assert_eq "BykeRuU redoes zellij buffer" 'zellij\nzellij' "${ST[BUFFER]-}"
assert_eq "BykeRuU restores zellij selection" "0|6|1" "${ST[SELS]-}"

zpty -w -n hxtest "2u"
drain 0.2
u2_out=$REPLY
read_state
assert_eq "2u undoes back to empty prompt" "" "${ST[BUFFER]-}"
[[ $u2_out != *$'\a'* ]] \
  && (( _t_pass += 1 )) \
  || { (( _t_fail += 1 )); print -ru2 -- "FAIL [2u count digit emitted ^G bell]"; }

# 15. Strict stock Helix Insert-mode exit (i, i+Right+Left, i+Delete, a, a+BS past anchor, a at EOL)
reset_prompt
zpty -w -n hxtest "echo hello world"$'\e'"gh5lmiwiXY"$'\e'
drain 0.25
read_state
assert_eq "live i + XY + Esc buffer" "echo XYhello world" "${ST[BUFFER]-}"
assert_eq "live i + XY + Esc preserves backward hello" "12|7|1" "${ST[SELS]-}"

zpty -w -n hxtest "i"$'\e[C'$'\e[D'$'\e'
drain 0.25
read_state
assert_eq "live i + Right + Left + Esc collapses to h" "7|8|1" "${ST[SELS]-}"

zpty -w -n hxtest "miwi"$'\e[3~'$'\e'
drain 0.25
read_state
assert_eq "live i + Delete + Esc shrinks XYhello to Yhello" "11|5|1" "${ST[SELS]-}"

zpty -w -n hxtest "aXY"$'\e'
drain 0.25
read_state
assert_eq "live a + XY + Esc selects YhelloXY" "5|13|1" "${ST[SELS]-}"

reset_prompt
zpty -w -n hxtest "ab cd"$'\e'"hmiwa"$'\x7f\x7f\x7f'" xy"$'\e'
drain 0.25
read_state
assert_eq "live a + BS past anchor + type + Esc stays at virtual EOL" "5|6|1" "${ST[SELS]-}"

zpty -w -n hxtest "aZZ"$'\e'
drain 0.25
read_state
assert_eq "live a at virtual EOL + ZZ + Esc stays at virtual EOL" "7|8|1" "${ST[SELS]-}"

# 16. Select-mode exit consistency (v ~ / v > / v ms" exit; v r <Esc> / v md( miss stay)
reset_prompt
zpty -w -n hxtest "echo foo"$'\e'"ghvl~"
drain 0.2
read_state
assert_eq "v + ~ exits Select mode" "hx-normal" "${ST[KEYMAP]-}"
assert_eq "v + ~ toggled case" "ECho foo" "${ST[BUFFER]-}"

zpty -w -n hxtest "vlr"$'\e'
drain 0.2
read_state
assert_eq "v + r + Esc stays in hx-select" "hx-select" "${ST[KEYMAP]-}"

zpty -w -n hxtest "md("
drain 0.2
read_state
assert_eq "v + md( miss stays in hx-select" "hx-select" "${ST[KEYMAP]-}"

zpty -w -n hxtest "ms\""
drain 0.2
read_state
assert_eq "v + ms\" exits to hx-normal" "hx-normal" "${ST[KEYMAP]-}"

# 17. Bracketed paste in hx-normal, hx-select, hx-insert-mc, and hx-minibuffer
reset_prompt
zpty -w -n hxtest "ab cd"$'\e'"ghmiw"$'\e[200~ZZ\rYY\e[201~'
drain 0.25
read_state
assert_eq "Normal bracketed paste normalizes CR and pastes before" 'ZZ\nYYab cd' "${ST[BUFFER]-}"
assert_eq "Normal bracketed paste selects pasted text" "0|5|1" "${ST[SELS]-}"

reset_prompt
zpty -w -n hxtest "abcdef"$'\e'"ghv2l"$'\e[200~ZZ\e[201~'
drain 0.25
read_state
assert_eq "Select bracketed paste inserts before cursor" "abZZcdef" "${ST[BUFFER]-}"
assert_eq "Select bracketed paste extends selection" "0|5|1" "${ST[SELS]-}"
assert_eq "Select bracketed paste exits to hx-normal" "hx-normal" "${ST[KEYMAP]-}"

reset_prompt
zpty -w -n hxtest "foo bar foo"$'\e'"%s"$'\e[200~foo\e[201~'$'\r'"c"$'\e[200~HI\e[201~'$'\e'
drain 0.35
read_state
assert_eq "Minibuffer + Insert-MC bracketed paste work end-to-end" "HI bar HI" "${ST[BUFFER]-}"

# 18. Chained multi-cursor undo/redo (checking SELS + BUFFER) and smart-case s + K live preview
reset_prompt
zpty -w -n hxtest "FOO bar foo"$'\e'"%sfoo"$'\r'"cAA"$'\e'"iBB"$'\e'
drain 0.35
read_state
assert_eq "smart-case s + chained mc edits buf" "AABB bar AABB" "${ST[BUFFER]-}"
zpty -w -n hxtest "u"
drain 0.2
read_state
assert_eq "chained mc undo 1 restores AA" "AA bar AA" "${ST[BUFFER]-}"
assert_eq "chained mc undo 1 restores cursors" "2 9|3 10|1" "${ST[SELS]-}"
zpty -w -n hxtest "u"
drain 0.2
read_state
assert_eq "chained mc undo 2 restores FOO bar foo" "FOO bar foo" "${ST[BUFFER]-}"
assert_eq "chained mc undo 2 restores both smart-case matches" "0 8|3 11|1" "${ST[SELS]-}"

reset_prompt
zpty -w -n hxtest "alpha"$'\e[13;5u'"beta"$'\e[13;5u'"gamma"$'\e'"%"$'\es'$'\e;'"Kta"
drain 0.3
read_state
assert_eq "K live preview inside minibuffer" "hx-minibuffer" "${ST[KEYMAP]-}"
assert_contains "K live preview highlights backward kept beta" "P6 10 bg=#2d4f67 memo=zsh-helix" "${ST[HL]-}"
zpty -w -n hxtest $'\r'
drain 0.2
read_state
assert_eq "K Enter keeps backward beta" "10|6|1" "${ST[SELS]-}"

# 19. C1: Up/Down/PageUp inside hx-insert-mc and hx-minibuffer do not leak ^[ into Normal mode
reset_prompt
zpty -w -n hxtest "foo bar foo"$'\e'"%sfoo"$'\r'"i"
drain 0.2
zpty -w -n hxtest $'\e[A'$'\e[5~'
drain 0.2
mc_nav_out=$REPLY
read_state
assert_eq "Up+PgUp in hx-insert-mc stays in hx-insert-mc" "hx-insert-mc" "${ST[KEYMAP]-}"
assert_eq "Up+PgUp in hx-insert-mc preserves buffer" "foo bar foo" "${ST[BUFFER]-}"
[[ $mc_nav_out != *$'\a'* ]] \
  && (( _t_pass += 1 )) \
  || { (( _t_fail += 1 )); print -ru2 -- "FAIL [Up+PgUp in hx-insert-mc emitted ^G]"; }
zpty -w -n hxtest $'\e'
drain 0.25

zpty -w -n hxtest "%sfoo"$'\e[A'$'\e[5~'
drain 0.2
mb_nav_out=$REPLY
read_state
assert_eq "Up+PgUp in hx-minibuffer stays in hx-minibuffer" "hx-minibuffer" "${ST[KEYMAP]-}"
[[ $mb_nav_out != *$'\a'* ]] \
  && (( _t_pass += 1 )) \
  || { (( _t_fail += 1 )); print -ru2 -- "FAIL [Up+PgUp in hx-minibuffer emitted ^G]"; }
zpty -w -n hxtest $'\e'
drain 0.25

# 20. E1: Live single-cursor a + Delete + Esc preserves selection
reset_prompt
zpty -w -n hxtest "echo hello world"$'\e'"gh5lmiwa"$'\e[3~'$'\e'
drain 0.25
read_state
assert_eq "live a + Delete + Esc buffer" "echo helloworld" "${ST[BUFFER]-}"
assert_eq "live a + Delete + Esc keeps hello selected" "5|10|1" "${ST[SELS]-}"

# 21. M4: viins Up history recall + Esc + u does not wipe recalled command
reset_prompt
zpty -w -n hxtest $'\e[A'$'\e'"u"
drain 0.25
read_state
assert_eq "viins Up recall + Esc + u preserves recalled history line" "echo last alpha" "${ST[BUFFER]-}"

# 22. Minibuffer s after u preserves redo stack for U
reset_prompt
zpty -w -n hxtest "alpha beta"$'\e'"ghmiwdu%sbeta"$'\r'"U"
drain 0.35
read_state
assert_eq "u -> s minibuffer -> U still redoes d" " beta" "${ST[BUFFER]-}"

zpty -d hxtest

print -- "pty tests: $_t_pass passed, $_t_fail failed"
(( _t_fail == 0 ))
