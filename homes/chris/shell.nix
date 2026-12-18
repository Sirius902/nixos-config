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

    initContent =
      ''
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
      '';

    envExtra = lib.mkIf isDarwin ''
      secretive_sock="$HOME/Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh"
      [ -S "$secretive_sock" ] && export SSH_AUTH_SOCK="$secretive_sock"
      [ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
    '';
  };
}
