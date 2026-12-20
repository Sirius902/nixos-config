{
  lib,
  osConfig ? {},
  pkgs,
  ...
}: let
  inherit (pkgs.stdenv.hostPlatform) isDarwin;
in {
  programs.zsh = {
    enable = true;
    # Skip duplicate compinit only when the host OS already calls it in /etc/zshrc.
    completionInit = lib.mkIf (osConfig.programs.zsh.enable or false) "";
    autosuggestion.enable = true;
    syntaxHighlighting.enable = true;
    defaultKeymap = "viins";

    initContent = lib.mkMerge [
      (''
          fpath=("${pkgs.pure-prompt}/share/zsh/site-functions" $fpath)
          autoload -Uz promptinit && promptinit
          prompt pure

          autoload -Uz edit-command-line
          zle -N edit-command-line
          bindkey '^x^e' edit-command-line
          bindkey '^R' history-incremental-search-backward

          scratch() {
            local dir
            dir=$(mktemp -d) || return
            echo "Scratch dir: $dir"
            (cd "$dir" && exec "$SHELL")
            rm -rf "$dir"
            echo "Cleaned up $dir"
          }
        ''
        + lib.optionalString isDarwin ''
          export PATH="$HOME/.local/bin:$PATH"
          export PATH="/opt/homebrew/bin:$PATH"
          export PATH="/usr/local/zfs/bin:$PATH"
        '')
      # Load after home-manager's zsh-syntax-highlighting (order 1500) so
      # selection highlights layer cleanly on top of syntax colors.
      (lib.mkOrder 1600 ''
        ZSH_HELIX_STYLE_SELECTION='bg=#2d4f67'
        ZSH_HELIX_STYLE_PRIMARY_SELECTION='bg=#2d4f67'
        ZSH_HELIX_STYLE_SECONDARY_CURSOR='fg=#223249,bg=#7aa89f'
        ZSH_HELIX_STYLE_JUMP_LABEL='fg=#ff5d62,bold'
        source "${pkgs.zsh-helix}/share/zsh-helix/zsh-helix.plugin.zsh"
        bindkey -M hx-normal 'Y' hx-yank-joined
        bindkey -M hx-select 'Y' hx-yank-joined
      '')
    ];

    envExtra = lib.mkIf isDarwin ''
      secretive_sock="$HOME/Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh"
      [ -S "$secretive_sock" ] && export SSH_AUTH_SOCK="$secretive_sock"
      [ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
    '';
  };
}
