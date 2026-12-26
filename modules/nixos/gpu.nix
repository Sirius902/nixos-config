{
  config,
  lib,
  ...
}: let
  cfg = config.my.gpu;
in {
  options.my.gpu = lib.mkOption {
    type = lib.types.nullOr (lib.types.enum ["amd" "nvidia"]);
    default = null;
    description = "GPU driver to configure.";
  };

  config = lib.mkIf (cfg != null) (lib.mkMerge [
    {
      hardware.graphics = {
        enable = true;
        enable32Bit = true;
      };
    }
    (lib.mkIf (cfg == "amd") {
      services.xserver.videoDrivers = ["amdgpu"];

      boot.kernelPatches = [
        {
          name = "amdgpu-dc-create-plane-state-preemption";
          patch = ../../patches/linux/amdgpu-dc-create-plane-state-preemption.patch;
        }
        {
          name = "amdgpu-remove-phantom-streams-without-plane";
          patch = ../../patches/linux/amdgpu-remove-phantom-streams-without-plane.patch;
        }
      ];
    })
    (lib.mkIf (cfg == "nvidia") {
      services.xserver.videoDrivers = ["nvidia"];

      hardware.nvidia = {
        powerManagement.enable = true;
        open = true;
        package = config.boot.kernelPackages.nvidiaPackages.latest;
      };
    })
  ]);
}
