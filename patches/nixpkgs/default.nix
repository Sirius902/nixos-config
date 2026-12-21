{
  base = {
    owner = "NixOS";
    repo = "nixpkgs";
    ref = "nixos-unstable";
  };

  fork = "Sirius902/nixpkgs";
  branch = "nixos-config";

  patches = [
    # Drop unused pkgs.path bind mount from gradle updateScript https://github.com/NixOS/nixpkgs/pull/605334
    {
      pr = 605334;
    }
  ];
}
