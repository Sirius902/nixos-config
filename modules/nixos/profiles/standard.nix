{pkgs, ...}: {
  imports = [
    ./base.nix
    ../jdk.nix
  ];

  systemd.tmpfiles.rules = [
    "d /mnt 0755 root root -"
  ];

  programs.nix-ld.enable = true;

  environment.systemPackages = [
    pkgs._7zz-rar
    pkgs.drill
    pkgs.lm_sensors
    pkgs.nvme-cli
    pkgs.pciutils
    pkgs.pv
    pkgs.smartmontools
    pkgs.unzip
    pkgs.wget
    pkgs.zip
  ];
}
