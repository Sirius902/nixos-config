{
  imports = [
    ../../modules/darwin/minimal.nix
    ../../modules/darwin/linux-builder.nix
  ];

  users.users.chris.home = "/Users/chris";

  home-manager.users.chris = {
    imports = [
      ../../homes/chris
      ../../modules/home/games/_2ship2harkinian.nix
      ../../modules/home/games/dusklight.nix
      ../../modules/home/games/shipwright.nix
    ];

    chris.desktop.enable = true;
  };

  system.stateVersion = 7;
}
