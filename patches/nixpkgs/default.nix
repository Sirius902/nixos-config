{
  base = {
    owner = "NixOS";
    repo = "nixpkgs";
    ref = "nixos-unstable";
  };

  fork = "Sirius902/nixpkgs";
  branch = "nixos-config";

  patches = [
    # Update nvtop staging path for Cargo 1.100's new build-dir layout https://github.com/NixOS/nixpkgs/pull/607267
    {
      commit = "4f79413b2afd45380d615fe650e8a817b022b5f1";
    }
    # Fix gnustep-base configure and header compatibility with Clang 23 https://github.com/NixOS/nixpkgs/pull/607236
    {
      commit = "58bb696fd723fa59d82e6522e8532e5b887a17a7";
    }
  ];
}
