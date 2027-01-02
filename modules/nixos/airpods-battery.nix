{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.airpodsBattery;
in {
  options.my.airpodsBattery = {
    enable = lib.mkEnableOption "Apple AirPods battery provider for BlueZ";
    package = lib.mkPackageOption pkgs "airpods-battery" {};
  };

  config = lib.mkIf (cfg.enable && config.hardware.bluetooth.enable) {
    systemd.services.airpods-battery = {
      description = "Apple AirPods battery provider for BlueZ";
      after = ["bluetooth.service"];
      bindsTo = ["bluetooth.service"];
      # bluetooth.target starts the unit on live NixOS switches;
      # bluetooth.service restarts it after manual bluetoothd restarts.
      wantedBy = ["bluetooth.target" "bluetooth.service"];
      unitConfig.ConditionPathIsDirectory = "/sys/class/bluetooth";

      serviceConfig = {
        ExecStart = lib.getExe cfg.package;
        DynamicUser = true;
        Restart = "on-failure";
        RestartSec = 5;

        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        DevicePolicy = "closed";
        IPAddressDeny = "any";
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        # PrivateNetwork stays off so AF_BLUETOOTH sees init_net HCI adapters.
        RestrictAddressFamilies = ["AF_UNIX" "AF_BLUETOOTH"];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = ["@system-service" "~@privileged" "~@resources"];
        UMask = "0077";
      };
    };
  };
}
