{
  base = {
    owner = "NixOS";
    repo = "nixpkgs";
    ref = "nixos-unstable";
  };

  fork = "Sirius902/nixpkgs";
  branch = "nixos-config";

  patches = [
    # Add luciole https://github.com/NixOS/nixpkgs/pull/589626
    {commit = "466de99114a38062999372499855ad43ac8b4336";}
  ];
}
