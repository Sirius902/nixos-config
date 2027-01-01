{
  imports = [
    ../../modules/darwin/minimal.nix
    ../../modules/darwin/linux-builder.nix
  ];

  users.users.chris.home = "/Users/chris";

  nix = {
    settings = {
      max-jobs = 2;
      cores = 8;
    };

    linux-builder.config.virtualisation = {
      cores = 14;
      darwin-builder.memorySize = 32 * 1024;
    };
  };

  home-manager.users.chris = {
    imports = [../../homes/chris];

    chris.desktop.enable = true;
  };

  system.stateVersion = 7;
}
