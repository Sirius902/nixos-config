{lib, ...}: {
  nix = {
    linux-builder = {
      enable = true;
      ephemeral = true;
      maxJobs = 2;
      config.virtualisation = {
        cores = lib.mkDefault 10;
        darwin-builder = {
          memorySize = lib.mkDefault (14 * 1024);
          diskSize = 64 * 1024;
        };
        # TODO(Sirius902) Drop once nixpkgs stops pinning the darwin entry of
        # `nixos/lib/qemu-common.nix` to `virt-11.0`, whose default GICv2 caps
        # guests at 8 vCPUs (below `cores = 10` above) and skips HVF's GICv3.
        qemu.options = ["-machine gic-version=max"];
      };
    };
    # NOTE(Sirius902) Required for linux-builder
    settings.trusted-users = ["@admin"];
  };

  launchd.daemons.linux-builder.serviceConfig = {
    LowPriorityIO = true;
    Nice = 15;
  };
}
