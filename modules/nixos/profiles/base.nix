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

  # Keep the OOM-killer off the remote-access path under memory pressure (sshd
  # is already -1000).
  systemd.services.tailscaled.serviceConfig = lib.mkIf config.services.tailscale.enable {
    OOMScoreAdjust = -900;
  };

  networking.networkmanager.enable = true;

  time.timeZone = "America/Los_Angeles";

  i18n.defaultLocale = "en_US.UTF-8";

  programs.git.enable = true;
  programs.nh.enable = true;
  environment.systemPackages = [
    pkgs.croc
    (
      if config.my.desktop.enable or false
      then pkgs.fastfetch
      else pkgs.fastfetch-unwrapped
    )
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
