{
  base = {
    owner = "NixOS";
    repo = "nixpkgs";
    ref = "nixos-unstable";
  };

  fork = "Sirius902/nixpkgs";
  branch = "nixos-config";

  patches = [
    # Align discord's updater patch with the new updater https://github.com/NixOS/nixpkgs/pull/596428
    {
      commit = "6199c76f81d2ab0d375f9202e4fbbb65eac20d17";
    }
    # TODO(Sirius902) Drop once nixpkgs' gradle update script stops binding nixpkgs.
    {
      file = ./gradle-drop-nixpkgs-bind.patch;
    }
  ];
}
