{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.secureBoot;
in {
  options.my.secureBoot.enable = lib.mkEnableOption "secure boot";

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [pkgs.sbctl];

    boot.loader.systemd-boot.enable = false;
    boot.loader.limine.enable = true;
    boot.loader.limine.efiSupport = true;
    boot.loader.limine.maxGenerations = lib.mkDefault 25;
    boot.loader.limine.secureBoot.enable = true;
    # TODO(Sirius902) Drop once limine-install-ng is the default Limine installer.
    boot.loader.limine.enableNg = true;
  };
}
