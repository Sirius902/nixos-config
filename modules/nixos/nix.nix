{
  config,
  lib,
  ...
}: let
  isDesktop = config.my.desktop.enable or false;

  oomRule = ''
    [Rule]
    MemoryPressureAbove=60%
    SwapUsageMax=60%
    LastingSec=15s
    Action=kill-all
  '';
in {
  nix = {
    daemonCPUSchedPolicy = "batch";
    daemonIOSchedClass =
      if isDesktop
      then "idle"
      else "best-effort";
    daemonIOSchedPriority = lib.mkIf (!isDesktop) 7;

    settings = {
      trusted-users = ["@wheel"];
      max-jobs = lib.mkDefault 1;
      cores = lib.mkDefault 2;
    };
  };

  environment.etc."systemd/oomd/rules.d/nix-oom.oomrule" = lib.mkIf config.systemd.oomd.enable {
    text = oomRule;
  };

  systemd = {
    # Single-component name (no hyphen) so systemd places it directly under
    # `-.slice` as a sibling to `user.slice` and `system.slice`.
    slices.nix = {
      description = "Nix Daemon and Build Slice";
      sliceConfig =
        {
          CPUWeight =
            if isDesktop
            then "idle"
            else 10;
          IOWeight =
            if isDesktop
            then 1
            else 10;
          MemoryHigh = lib.mkDefault "50%";
          MemoryMax = lib.mkDefault "65%";
          # Systemd scales MemorySwapMax percentages against physical RAM.
          MemorySwapMax = lib.mkDefault "20%";
        }
        // lib.optionalAttrs config.systemd.oomd.enable {
          OOMRules = "nix-oom";
        };
    };

    slices.user = lib.mkIf isDesktop {
      sliceConfig.MemoryLow = lib.mkDefault "25%";
    };

    services = {
      nix-daemon.serviceConfig = {
        Slice = "nix.slice";
        Nice =
          if isDesktop
          then 19
          else 15;
        OOMScoreAdjust = 1000;
        OOMPolicy = "continue";
      };

      systemd-oomd.reloadTriggers = lib.mkIf config.systemd.oomd.enable [
        config.environment.etc."systemd/oomd/rules.d/nix-oom.oomrule".source
      ];
    };
  };
}
