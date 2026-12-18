{
  base = {
    owner = "NixOS";
    repo = "nixpkgs";
    ref = "nixos-unstable";
  };

  fork = "Sirius902/nixpkgs";
  branch = "nixos-config";

  patches = [
    # TODO(Sirius902) Drop once nixpkgs' gradle update script stops binding nixpkgs.
    {
      file = ./gradle-drop-nixpkgs-bind.patch;
    }
  ];
}
