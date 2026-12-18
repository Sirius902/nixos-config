{
  config,
  lib,
  ...
}: let
  cfg = config.my.vfio;
in {
  options.my.vfio = {
    enable = lib.mkEnableOption "vfio";

    cpu = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum ["amd" "intel"]);
      default = null;
      description = "CPU vendor for IOMMU kernel parameters.";
    };

    gpu = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum ["amdgpu" "nvidia"]);
      default = null;
      description = "Host GPU driver to order after vfio-pci via modprobe softdep.";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.kernelModules = ["vfio-pci" "vfio" "vfio-iommu-type1"];

    boot.kernelParams =
      lib.optional (cfg.cpu == "intel") "intel_iommu=on"
      ++ lib.optional (cfg.cpu != null) "iommu=pt";

    boot.extraModprobeConfig = lib.optionalString (cfg.gpu != null) ''
      softdep ${cfg.gpu} pre: vfio-pci
    '';
  };

  # NOTE(Sirius902) For AMD GPU it seems you must set some weird KVM settings to
  # get single GPU passthrough to work.
  # https://forum.level1techs.com/t/vfio-pass-through-working-on-9070xt/227194
  #
  # ```xml
  # <hyperv>
  #   <vendor_id state='on' value='myv3nd0r1d'/>
  # </hyperv>
  # <kvm>
  #   <hidden state='on'/>
  # </kvm>
  # ```
}
