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

  # Ship resolves its data dir via SDL_GetPrefPath (Linux) or Info.plist
  # SHIP_HOME (Darwin) and keys EnabledMods on archive file stems. Names are
  # spelled out explicitly because baseNameOf would keep store path context.
  modLinks = mkModLinks {
    linuxDirs = map (name: "${name}/mods") appShortNames;
    darwinDirs = map (name: "Library/Application Support/com.shipofharkinian.${name}/mods") appShortNames;
    mods = {
      "daruniasjoy.otr" = "${pkgs.darunias-joy}/share/darunias-joy/daruniasjoy.otr";
      "ganondorfsorgan.otr" = "${pkgs.ganondorfs-organ}/share/ganondorfs-organ/ganondorfsorgan.otr";
    };
  };
in {
  imports = [./options.nix];

  my.games.packages = [
    pkgs.shipwright
    pkgs.shipwright_stable
    pkgs.shipwright-ap
  ];

  home.file = modLinks.homeFile;
  xdg.dataFile = modLinks.dataFile;
}
