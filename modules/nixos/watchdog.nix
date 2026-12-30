{
  config,
  lib,
  ...
}: let
  cfg = config.my.watchdog;
in {
  options.my.watchdog = {
    enable = lib.mkEnableOption "watchdog and automatic kernel panic recovery";

    panicTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Seconds to wait before rebooting after a kernel panic.";
    };

    runtimeTimeout = lib.mkOption {
      type = lib.types.str;
      default = "30s";
      description = "Systemd RuntimeWatchdogSec value.";
    };

    rebootTimeout = lib.mkOption {
      type = lib.types.str;
      default = "2min";
      description = "Systemd RebootWatchdogSec value (or \"off\").";
    };

    softdog = lib.mkEnableOption "kernel softdog instead of a hardware watchdog";
  };

  config = lib.mkIf cfg.enable {
    boot.kernelParams = [
      "panic=${toString cfg.panicTimeout}"
      "oops=panic"
    ];

    boot.kernel.sysctl = {
      "kernel.softlockup_panic" = 1;
      "kernel.hardlockup_panic" = 1;
    };

    boot.kernelModules = lib.mkIf cfg.softdog ["softdog"];
    # Panic instead of emergency_restart so pstore archives the watchdog timeout.
    boot.extraModprobeConfig = lib.mkIf cfg.softdog "options softdog soft_panic=1";

    systemd.settings.Manager = {
      RuntimeWatchdogSec = cfg.runtimeTimeout;
      RebootWatchdogSec = cfg.rebootTimeout;
    };
  };
}
