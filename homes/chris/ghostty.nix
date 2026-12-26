{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (pkgs.stdenv.hostPlatform) isDarwin isLinux;
in {
  config = lib.mkIf config.chris.desktop.enable {
    programs.ghostty = {
      enable = true;
      package =
        if isDarwin
        then pkgs.ghostty-bin
        else pkgs.ghostty;
      settings =
        {
          theme = "Kanagawa Wave";
          font-size =
            if isDarwin
            then 16
            else 14;
          font-family =
            ["JetBrainsMonoNL Nerd Font Mono"]
            # Ghostty reuses any fallback font it has already loaded before asking
            # fontconfig, so whichever loads first would otherwise take every glyph it has.
            ++ lib.optionals isLinux ["DejaVu Sans Mono" "Noto Sans Mono CJK JP"];
          clipboard-read = "deny";
        }
        // lib.optionalAttrs isDarwin {
          auto-update = "off";
          macos-option-as-alt = true;
        }
        // lib.optionalAttrs isLinux {
          keybind = [
            "shift+ctrl+up=goto_split:top"
            "shift+ctrl+down=goto_split:bottom"
            "shift+ctrl+left=goto_split:left"
            "shift+ctrl+right=goto_split:right"
            "ctrl+alt+up=resize_split:up,10"
            "ctrl+alt+down=resize_split:down,10"
            "ctrl+alt+left=resize_split:left,10"
            "ctrl+alt+right=resize_split:right,10"
          ];
        };
    };
  };
}
