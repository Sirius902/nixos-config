{
  config,
  lib,
  modulesPath,
  pkgs,
  ...
}: {
  imports = [
    (modulesPath + "/installer/netboot/netboot-base.nix")
    ../../modules/nixos/profiles/installer.nix
  ];

  # Prebuilt closures are copied in directly; keep the squashfs initrd lean.
  system.installer.channel.enable = false;
  system.extraDependencies = lib.mkForce [];

  boot.consoleLogLevel = 3;

  services.openssh.settings.PermitRootLogin = lib.mkForce "prohibit-password";
  users.users.root.openssh.authorizedKeys.keys = import ../../homes/chris/ssh-authorized-keys.nix;

  # TODO(Sirius902) Drop once nixpkgs stops callPackage-injecting pkgs.symlinks
  # into makeInitrdNG's `symlinks ? {}` parameter when netboot.nix omits it.
  system.build.netbootRamdisk = lib.mkForce (pkgs.makeInitrdNG {
    inherit (config.boot.initrd) compressor compressorArgs;
    prepend = ["${config.system.build.initialRamdisk}/initrd"];
    symlinks = {};
    contents = [
      {
        source = config.system.build.squashfsStore;
        target = "/nix-store.squashfs";
      }
    ];
  });

  # Bundle kexec-tools (doas resets PATH), use kexec_file_load for UEFI handoff,
  # and go through systemd so ZFS pools sync cleanly before jumping.
  system.build.kexecScript = lib.mkForce (pkgs.writeShellScript "kexec-boot" ''
    set -euo pipefail
    script_dir=$(cd -- "$(dirname -- "''${BASH_SOURCE[0]}")" &>/dev/null && pwd)
    ${lib.getExe' pkgs.kexec-tools "kexec"} -s --load "$script_dir/bzImage" \
      --initrd="$script_dir/initrd.gz" \
      --command-line "init=${config.system.build.toplevel}/init ${toString config.boot.kernelParams}"
    exec systemctl kexec
  '');

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
