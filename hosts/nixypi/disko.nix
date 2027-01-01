{pkgs, ...}: let
  dataSerial = "ROG_ESD-S1C_S1D0NT006215-0:0";
  dataDevice = "/dev/disk/by-id/usb-${dataSerial}-part1";

  mkSrvMount = subvol: {
    device = dataDevice;
    fsType = "btrfs";
    options = [
      "subvol=${subvol}"
      "compress=zstd"
      "noatime"
      "noexec"
      "nosuid"
      "nodev"
      "nofail"
      "x-systemd.device-timeout=10s"
    ];
  };
in {
  imports = [
    ../../modules/nixos/disko/raspberry-pi.nix
  ];

  my.disko.raspberryPi = {
    enable = true;
    device = "/dev/disk/by-id/mmc-ED2S5_0x950a558a";
  };

  systemd.tmpfiles.rules = [
    "d /media/data 0755 root root -"
    "d /media/data/srv 0755 root root -"
  ];

  # Pin autoScrub to the internal SD Btrfs root so an unplugged nofail USB SSD
  # does not fail the standard scrub unit; DATA uses btrfs-scrub-data below.
  services.btrfs.autoScrub.fileSystems = ["/nix"];

  # External USB SSD stays outside disko.devices.disk so SD reinstalls
  # neither require it attached nor risk wiping/relabeling it.
  fileSystems."/media/data/srv/savesync" = mkSrvMount "@srv-savesync";

  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="block", ENV{SYSTEMD_READY}!="0", ENV{DEVTYPE}=="partition", ENV{ID_SERIAL}=="${dataSerial}", ENV{ID_FS_TYPE}=="btrfs", ENV{ID_FS_LABEL}=="DATA", TAG+="systemd", ENV{SYSTEMD_WANTS}+="media-data-srv-savesync.mount"
  '';

  systemd.services.btrfs-scrub-data = {
    description = "Btrfs scrub on external DATA SSD";
    bindsTo = ["media-data-srv-savesync.mount"];
    after = ["media-data-srv-savesync.mount"];
    conflicts = ["shutdown.target" "sleep.target"];
    before = ["shutdown.target" "sleep.target"];
    unitConfig.ConditionPathIsMountPoint = "/media/data/srv/savesync";
    serviceConfig = {
      Type = "simple";
      ExecStart = "${pkgs.btrfs-progs}/bin/btrfs scrub start -B /media/data/srv/savesync";
      ExecStop = "-${pkgs.btrfs-progs}/bin/btrfs scrub cancel /media/data/srv/savesync";
      Nice = 19;
      IOSchedulingClass = "idle";
      CPUSchedulingPolicy = "idle";
      StateDirectory = "btrfs";
      CapabilityBoundingSet = ["CAP_SYS_ADMIN" "CAP_DAC_READ_SEARCH"];
      NoNewPrivileges = true;
      PrivateNetwork = true;
      PrivateMounts = true;
      ProtectHostname = true;
      ProtectClock = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = ["AF_UNIX"];
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallFilter = ["@system-service" "~@mount"];
      SystemCallArchitectures = "native";
    };
  };

  systemd.timers.btrfs-scrub-data = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnCalendar = "monthly";
      AccuracySec = "1d";
      Persistent = true;
    };
  };
}
