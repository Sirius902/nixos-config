{
  lib,
  pkgs,
  ...
}: let
  inherit (import ./mods.nix {inherit lib pkgs;}) mkModLinks;

  # appShortName per fork; stable.nix and ap/package.nix patch it so each gets
  # its own data directory.
  appShortNames = [
    "soh"
    "soh-stable"
    "soh-ap"
  ];

  # Ship resolves its data directory with SDL_GetPrefPath under XDG_DATA_HOME on
  # Linux, and with the SHIP_HOME that Info.plist's LSEnvironment sets on darwin.
  # SequenceOTRizer names these archives and Ship keys its EnabledMods list on
  # the file stem, so the basenames are load-bearing. They are spelled out
  # rather than taken with baseNameOf because a link target may not carry the
  # store path context that would come with it.
  modLinks = mkModLinks {
    linuxDirs = map (name: "${name}/mods") appShortNames;
    darwinDirs = map (name: "Library/Application Support/com.shipofharkinian.${name}/mods") appShortNames;
    mods = {
      "daruniasjoy.otr" = "${pkgs.darunias-joy}/share/darunias-joy/daruniasjoy.otr";
      "ganondorfsorgan.otr" = "${pkgs.ganondorfs-organ}/share/ganondorfs-organ/ganondorfsorgan.otr";
    };
  };
in {
  home = {
    packages = [
      pkgs.shipwright
      pkgs.shipwright_stable
      pkgs.shipwright-ap
    ];
    file = modLinks.homeFile;
  };

  xdg.dataFile = modLinks.dataFile;
}
