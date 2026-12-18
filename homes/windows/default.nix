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
  # TODO(Sirius902) Confirm on Windows, which has no /dev/tty, that lazygit
  # draws without the redirect.
  programs.helix.settings.keys.normal.C-g = lib.mkForce [":write-all" ":insert-output lazygit" ":redraw" ":reload-all"];
}
