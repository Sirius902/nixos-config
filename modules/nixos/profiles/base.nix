{
  config,
  inputs,
  lib,
  options,
  pkgs,
  ...
}: {
  imports = [
    inputs.impermanence.nixosModules.default
    inputs.secrets.nixosModules.default
    inputs.home-manager.nixosModules.default
    ../kernel.nix
    ../nix.nix
    ../openssh.nix
    ../zfs.nix
    ../watchdog.nix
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
    ];
    files = ["/etc/machine-id"];
  };

  # Keep host keys in /persist directly instead of bind-mounting /etc/ssh:
  # impermanence mounts /etc/ssh in stage 2, after initrd activation has already
  # run sops-nix (setupSecretsForUsers) and populated /etc/ssh/* (sshd_config,
  # authorized_keys.d).
  services.openssh.hostKeys = lib.mkDefault (
    map (k: k // {path = "/persist" + k.path;}) options.services.openssh.hostKeys.default
  );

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

  services.resolved = {
    # Must be enabled due to https://github.com/tailscale/tailscale/issues/4254.
    enable = lib.mkIf config.services.tailscale.enable true;
    settings.Resolve = lib.mkIf config.services.resolved.enable {
      LLMNR = lib.mkDefault false;
      MulticastDNS = lib.mkDefault false;
    };
  };

  # Keep the OOM-killer off the remote-access path under memory pressure.
  # sshd is omitted from OOMScoreAdjust: OpenSSH self-sets -1000 on the
  # listener and restores its startup score on sshd-session children.
  systemd.services = {
    sshd.serviceConfig = lib.mkIf (config.services.openssh.enable && !config.services.openssh.startWhenNeeded) {
      OOMPolicy = "continue";
    };
    tailscaled.serviceConfig = lib.mkIf config.services.tailscale.enable {
      OOMScoreAdjust = -900;
    };
    NetworkManager.serviceConfig = lib.mkIf config.networking.networkmanager.enable {
      OOMScoreAdjust = -900;
    };
    systemd-resolved.serviceConfig = lib.mkIf config.services.resolved.enable {
      OOMScoreAdjust = -900;
    };
  };

  services.zfs.autoScrub.enable = lib.mkIf config.boot.zfs.enabled (lib.mkDefault true);

  zramSwap = {
    enable = true;
    algorithm = lib.mkDefault "zstd";
    memoryPercent = lib.mkDefault 50;
  };

  boot.kernel.sysctl = {
    "vm.swappiness" = lib.mkDefault (
      if config.boot.zfs.enabled
      then 133
      else 180
    );
    # zram has no rotational seek penalty; avoid decompressing 8-page swap clusters
    # and raise kswapd's free-memory headroom so background reclaim avoids stalls.
    "vm.page-cluster" = 0;
    "vm.watermark_boost_factor" = 0;
    "vm.watermark_scale_factor" = 125;
  };

  networking.networkmanager.enable = true;

  time.timeZone = "America/Los_Angeles";

  i18n.defaultLocale = "en_US.UTF-8";

  programs.git.enable = true;
  programs.nh.enable = true;
  programs.zsh.enable = true;

  users.users.chris = {
    isNormalUser = true;
    shell = pkgs.zsh;
    extraGroups =
      ["networkmanager" "wheel"]
      ++ lib.optional config.boot.zfs.enabled "zfs-admin";
    openssh.authorizedKeys.keys = import ../../../homes/chris/ssh-authorized-keys.nix;
  };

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
    pkgs.glow
    pkgs.htop
    pkgs.jq
    pkgs.just
    pkgs.man-pages
    pkgs.man-pages-posix
    pkgs.nvd
    pkgs.parted
    pkgs.ripgrep
    pkgs.usbutils
    pkgs.xxd
  ];
}
