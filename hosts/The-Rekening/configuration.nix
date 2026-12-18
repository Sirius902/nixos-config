{
  imports = [
    ../../modules/darwin/minimal.nix
    ../../modules/darwin/linux-builder.nix
  ];

  users.users.chris.home = "/Users/chris";

  home-manager.users.chris = {
    imports = [../../homes/chris];

    chris.desktop.enable = true;
  };

  system.stateVersion = 7;
}
