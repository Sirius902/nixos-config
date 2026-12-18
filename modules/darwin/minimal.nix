{
  inputs,
  pkgs,
  ...
}: {
  imports = [
    inputs.home-manager.darwinModules.default
    ../tmux.nix
  ];

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = {inherit inputs;};
  };

  nix.settings.trusted-users = ["@admin"];

  programs.nh.enable = true;
  environment.systemPackages = [pkgs.just];

  fonts.packages = [pkgs.nerd-fonts.jetbrains-mono];

  nixpkgs.hostPlatform = "aarch64-darwin";

  security.pam.services.sudo_local.touchIdAuth = true;
}
