{
  lib,
  modulesPath,
  ...
}: {
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
  ];

  boot.initrd.availableKernelModules = [
    "pcie-brcmstb"
    "reset-raspberrypi"
    "usb_storage"
    "usbhid"
    "vc4"
    "xhci_pci"
  ];

  nixpkgs.hostPlatform = lib.mkDefault "aarch64-linux";
}
