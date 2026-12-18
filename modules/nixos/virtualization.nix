{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.virtualization;
in {
  options.my.virtualization.enable = lib.mkEnableOption "libvirtd virtualization";

  config = lib.mkIf cfg.enable {
    virtualisation.libvirtd = {
      enable = true;
      qemu = {
        package = pkgs.qemu_kvm;
        swtpm.enable = true;
        vhostUserPackages = [pkgs.virtiofsd];
      };
    };

    programs.virt-manager.enable = true;

    # Guests' DHCP and DNS requests to libvirt on the bridge must pass the NixOS firewall.
    networking.firewall.interfaces.virbr0 = {
      allowedTCPPorts = [53];
      allowedUDPPorts = [53 67];
    };
  };
}
