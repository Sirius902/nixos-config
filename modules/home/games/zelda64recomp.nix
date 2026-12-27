{
  lib,
  pkgs,
  ...
}: {
  imports = [./options.nix];

  config = lib.mkIf (lib.meta.availableOn pkgs.stdenv.hostPlatform pkgs.zelda64recomp) {
    my.games.packages = [pkgs.zelda64recomp];

    xdg.configFile = {
      "Zelda64Recompiled/mods/mm_recomp_rando.nrm".source = "${pkgs.mm-recomp-rando}/share/mm-recomp-rando/mm_recomp_rando.nrm";
      "Zelda64Recompiled/mods/APCpp-Glue.so".source = "${pkgs.apcpp-glue}/lib/apcpp-glue/APCpp-Glue.so";
    };
  };
}
