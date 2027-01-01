{
  lib,
  pkgs,
  ...
}: let
  inherit (import ./mods.nix {inherit lib pkgs;}) mkModLinks;

  # 2 Ship resolves its data directory with SDL_GetPrefPath under XDG_DATA_HOME
  # on Linux, and with the SHIP_HOME that Info.plist's LSEnvironment sets on
  # darwin. Its appShortName is 2ship, and its bundle id is its own rather than
  # one of Ship of Harkinian's.
  modLinks = mkModLinks {
    linuxDirs = ["2ship/mods"];
    darwinDirs = ["Library/Application Support/com.2ship2harkinian.2s2h/mods"];
    mods = {
      "japasjams.otr" = "${pkgs.japas-jams}/share/japas-jams/japasjams.otr";
    };
  };
in {
  imports = [./options.nix];

  my.games.packages = [pkgs._2ship2harkinian];

  home.file = modLinks.homeFile;
  xdg.dataFile = modLinks.dataFile;
}
