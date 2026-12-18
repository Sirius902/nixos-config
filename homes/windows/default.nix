{lib, ...}: {
  imports = [
    ../../modules/home/helix.nix
    ../../modules/home/zellij
  ];

  # Only the generated files are used; nothing activates this home.
  home = {
    username = "chris";
    homeDirectory = "/var/empty";
    stateVersion = "26.11";
  };

  programs.zellij.settings.default_shell = "pwsh";
  # Windows has no /dev/tty; open lazygit in a floating Zellij pane and wait for it to close.
  programs.helix.settings.keys.normal.C-g = lib.mkForce [":write-all" ":sh zellij run -f -c --blocking -- lazygit" ":redraw" ":reload-all"];
}
