{
  lib,
  modulesPath,
  ...
}: {
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
  ];

  boot.initrd.availableKernelModules = ["usb_storage" "usbhid" "vc4"];

  nixpkgs.hostPlatform = lib.mkDefault "aarch64-linux";
}
