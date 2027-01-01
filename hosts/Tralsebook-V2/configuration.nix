{
  imports = [
    ../../modules/darwin/minimal.nix
    ../../modules/darwin/linux-builder.nix
  ];

  users.users.chris.home = "/Users/chris";

  nix.settings = {
    max-jobs = 2;
    cores = 4;
  };

  home-manager.users.chris = {
    imports = [
      ../../homes/chris
      ../../modules/home/games/_2ship2harkinian.nix
      ../../modules/home/games/dusklight.nix
      ../../modules/home/games/shipwright.nix
      ../../modules/home/savesync
      ../../modules/home/savesync/games.nix
    ];

    chris.desktop.enable = true;
    my.savesync.enable = true;

    home.sessionVariables.SOPS_AGE_KEY_CMD = "security find-generic-password -a chris -s sops-admin-key -w";
  };

  system.stateVersion = 7;
}
