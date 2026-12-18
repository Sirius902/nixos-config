{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: {
  imports = [
    inputs.impermanence.nixosModules.default
    inputs.secrets.nixosModules.default
    inputs.home-manager.nixosModules.default
    ../kernel.nix
    ../../tmux.nix
    ../openssh.nix
    ../zfs.nix
    ../memory.nix
  ];

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = {inherit inputs;};
  };

  environment.persistence."/persist" = {
    hideMounts = true;
    directories = [
      {
        directory = "/etc/NetworkManager/system-connections";
        mode = "0700";
      }
      "/etc/ssh"
    ];
    files = ["/etc/machine-id"];
  };

  nix.settings.trusted-users = ["@wheel"];

  security.doas = {
    enable = true;
    extraRules = [
      {
        groups = ["wheel"];
        keepEnv = true;
        persist = true;
      }
    ];
  };
  security.sudo.enable = false;

  # Must be enabled due to https://github.com/tailscale/tailscale/issues/4254.
  services.resolved.enable = lib.mkIf config.services.tailscale.enable true;

  networking.networkmanager.enable = true;

  time.timeZone = "America/Los_Angeles";

  i18n.defaultLocale = "en_US.UTF-8";

  documentation.dev.enable = true;

  programs.git.enable = true;
  programs.nh.enable = true;
  environment.systemPackages = [
    pkgs.fastfetch
    pkgs.file
    pkgs.fzf
    pkgs.ghostty.terminfo
    pkgs.htop
    pkgs.jq
    pkgs.just
    pkgs.man-pages
    pkgs.man-pages-posix
    pkgs.nvd
    pkgs.parted
    pkgs.ripgrep
    pkgs.sops
    pkgs.usbutils
    pkgs.xxd
  ];
}
