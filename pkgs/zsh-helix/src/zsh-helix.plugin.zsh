# zsh-helix — Helix selection-first modal editing for Zsh ZLE.
#
# Configurable variables (set before or after sourcing):
#   ZSH_HELIX_START_MODE             insert (default) | normal
#   ZSH_HELIX_HISTORY_ON_JK          1 (default) | 0
#   ZSH_HELIX_JUMP_LABEL_ALPHABET    2-char gw label alphabet (default: abcdefghijklmnopqrstuvwxyz)
#   ZSH_HELIX_STYLE_SELECTION        ZLE highlight spec; unset uses zle_highlight region / standout
#   ZSH_HELIX_STYLE_PRIMARY_SELECTION  ZLE highlight spec; unset falls back to ZSH_HELIX_STYLE_SELECTION
#   ZSH_HELIX_STYLE_SECONDARY_CURSOR ZLE highlight spec; unset uses standout,underline
#   ZSH_HELIX_STYLE_JUMP_LABEL       ZLE highlight spec for gw labels; unset uses bold,standout
#   ZSH_HELIX_CURSOR_INSERT          DECSCUSR code (unset follows Ghostty cursor:steady or 5/6)
#   ZSH_HELIX_CURSOR_NORMAL          DECSCUSR code (unset follows Ghostty cursor:steady or 1/2)
#   ZSH_HELIX_CURSOR_SELECT          DECSCUSR code (unset follows Ghostty cursor:steady or 3/4)

# Guard against double-sourcing while still allowing reload if explicitly unset.
(( ${+_HX_LOADED} )) && return 0
typeset -gi _HX_LOADED=1

# Resolve plugin directory safely regardless of FUNCTION_ARGZERO / sourcing context.
typeset -g _HX_DIR=${${(%):-%x}:A:h}

: ${ZSH_HELIX_START_MODE:=insert}
: ${ZSH_HELIX_HISTORY_ON_JK:=1}
: ${ZSH_HELIX_JUMP_LABEL_ALPHABET:=abcdefghijklmnopqrstuvwxyz}

# Ensure ZLE and standard modules are loaded.
zmodload zsh/zle 2>/dev/null || return 1
zmodload zsh/zleparameter 2>/dev/null || true

source "$_HX_DIR/lib/core.zsh"
source "$_HX_DIR/lib/motions.zsh"
source "$_HX_DIR/lib/objects.zsh"
source "$_HX_DIR/lib/editing.zsh"
source "$_HX_DIR/lib/multicursor.zsh"
source "$_HX_DIR/lib/search.zsh"
source "$_HX_DIR/lib/ui.zsh"

_hx_init
