{
  config,
  lib,
  ...
}: let
  cfg = config.my.memory;
  ram = cfg.ramGiB;

  zramPercentFor =
    if ram == null
    then 50
    else if ram <= 2
    then 150
    else if ram <= 4
    then 100
    else if ram <= 16
    then 50
    else if ram <= 48
    then 33
    else 25;

  swappinessFor =
    if ram != null && ram <= 2
    then 150
    else 133;

  arcMaxGiBFor =
    if config.boot.zfs.enabled && ram != null
    then lib.max 1 (ram * 3 / 8)
    else null;
in {
  options.my.memory = {
    enable = lib.mkEnableOption "zram swap, swappiness, and optional ZFS ARC cap";

    ramGiB = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 32;
      description = "Physical RAM in GiB; drives default zramPercent, swappiness, and ZFS arcMaxGiB.";
    };

    zramPercent = lib.mkOption {
      type = lib.types.ints.positive;
      default = zramPercentFor;
      defaultText = lib.literalMD "derived from `ramGiB`";
      description = "Logical zram capacity as a percentage of RAM.";
    };

    zramAlgorithm = lib.mkOption {
      type = lib.types.str;
      default = "zstd";
      example = "lz4";
      description = "zram compression algorithm.";
    };

    swappiness = lib.mkOption {
      type = lib.types.ints.between 0 200;
      default = swappinessFor;
      defaultText = lib.literalMD "derived from `ramGiB` (150 if ≤2 GiB, else 133)";
      description = "vm.swappiness tuned for in-RAM zram swap.";
    };

    arcMaxGiB = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = arcMaxGiBFor;
      defaultText = lib.literalMD "`ramGiB * 3 / 8` on ZFS hosts, `null` otherwise";
      description = "ZFS ARC cap in GiB via modprobe (null leaves ARC uncapped).";
    };
  };

  config = lib.mkIf cfg.enable {
    warnings =
      lib.optional (cfg.ramGiB == null)
      "my.memory.enable is set without my.memory.ramGiB; using fallback defaults.";

    zramSwap = {
      enable = true;
      algorithm = cfg.zramAlgorithm;
      memoryPercent = cfg.zramPercent;
    };

    boot.kernel.sysctl."vm.swappiness" = cfg.swappiness;

    boot.extraModprobeConfig =
      lib.mkIf (cfg.arcMaxGiB != null)
      "options zfs zfs_arc_max=${toString (cfg.arcMaxGiB * 1024 * 1024 * 1024)}";
  };
}
