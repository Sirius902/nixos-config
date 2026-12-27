{
  lib,
  pkgs,
  ...
}: let
  inherit (import ./mods.nix {inherit lib pkgs;}) mkModLinks;

  # Dusklight resolves its user directory with SDL_GetPrefPath under
  # XDG_DATA_HOME on Linux and Application Support on darwin; AppInfo is
  # TwilitRealm/Dusklight. The forks pin older revisions under their own
  # AppName, where these bundles have no ABI guarantee.
  modLinks = mkModLinks {
    linuxDirs = ["TwilitRealm/Dusklight/mods"];
    darwinDirs = ["Library/Application Support/TwilitRealm/Dusklight/mods"];
    mods = {
      "randomizer.dusk" = "${pkgs.dusklight-randomizer}/lib/dusklight-randomizer/randomizer.dusk";
      "cosmetics.dusk" = "${pkgs.dusklight-cosmetics}/lib/dusklight-cosmetics/cosmetics.dusk";
    };
  };
in {
  imports = [./options.nix];

  config = lib.mkIf (lib.meta.availableOn pkgs.stdenv.hostPlatform pkgs.dusklight) {
    my.games.packages = [
      pkgs.dusklight
      pkgs.dusklight-ap
    ];

    home.file = modLinks.homeFile;
    xdg.dataFile = modLinks.dataFile;
  };
}
