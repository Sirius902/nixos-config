{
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
}
