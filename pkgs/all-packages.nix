{pkgs}: {
  anchor-server = pkgs.callPackage ./anchor-server/package.nix {};

  archipelago = pkgs.callPackage ./archipelago/package.nix {
    extraPythonPackages = ps: [
      # Needed by Twilight Princess Client.
      ps.tkinter
    ];
  };
  enemizer-cli = pkgs.callPackage ./enemizer-cli/package.nix {};
  sni = pkgs.callPackage ./sni/package.nix {};

  clang-format_14 = pkgs.callPackage ./clang-format_14/package.nix {};

  gcfeederd = pkgs.callPackage ./gcfeederd/package.nix {};
  gcviewer = pkgs.callPackage ./gcviewer/package.nix {};

  gamecube-loader = pkgs.callPackage ./ghidra-extensions/gamecube-loader/package.nix {};
  xex-loader-wv = pkgs.callPackage ./ghidra-extensions/xex-loader-wv/package.nix {};

  keymapp = pkgs.callPackage ./keymapp/package.nix {};

  kh-melon-mix = pkgs.callPackage ./kh-melon-mix/package.nix {};

  kytyps5 = pkgs.callPackage ./kytyps5/package.nix {};
  kytyps5-qtlauncher = pkgs.callPackage ./kytyps5/qtlauncher/package.nix {};
  kytyps5_chenxiao = pkgs.callPackage ./kytyps5/chenxiao.nix {};
  kytyps5-qtlauncher_chenxiao = pkgs.callPackage ./kytyps5/qtlauncher/chenxiao.nix {};

  mm-recomp-rando = pkgs.callPackage ./mm-recomp-rando/package.nix {};
  apcpp-glue = pkgs.callPackage ./mm-recomp-rando/glue.nix {};

  sequence-otrizer = pkgs.callPackage ./sequence-otrizer/package.nix {};
  darunias-joy = pkgs.callPackage ./darunias-joy/package.nix {};
  ganondorfs-organ = pkgs.callPackage ./ganondorfs-organ/package.nix {};
  japas-jams = pkgs.callPackage ./japas-jams/package.nix {};

  shipwright = pkgs.callPackage ./shipwright/package.nix {};
  shipwright_stable =
    (pkgs.callPackage ./shipwright/package.nix {
      appName = "soh-stable";
      desktopName = "Ship of Harkinian (Stable)";
      hasAssetsLicense = false;
      hasRandoLogic = false;
    })
    .overrideAttrs (import ./shipwright/stable.nix {inherit (pkgs) lib nix-update-script stdenv;});
  shipwright-ap = pkgs.callPackage ./shipwright/ap/package.nix {};
  _2ship2harkinian = pkgs.callPackage ./_2ship2harkinian/package.nix {};

  wwrando = pkgs.callPackage ./wwrando/package.nix {};
  wwrando-ap = pkgs.callPackage ./wwrando-ap/package.nix {};

  dusklight = pkgs.callPackage ./dusklight/package.nix {};
  dusklight-ap = pkgs.callPackage ./dusklight/ap/package.nix {};
  dusklight-tphd = pkgs.callPackage ./dusklight/tphd/package.nix {};
  dusklight-randomizer = pkgs.callPackage ./dusklight/mods/randomizer.nix {};
  dusklight-cosmetics = pkgs.callPackage ./dusklight/mods/cosmetics.nix {};

  wrye-bash = pkgs.callPackage ./wrye-bash/package.nix {};
  loot = pkgs.callPackage ./loot/package.nix {};

  tes3mp = pkgs.callPackage ./tes3mp/package.nix {};
  tes3mp-server = (pkgs.callPackage ./tes3mp/package.nix {buildServer = true;}).overrideAttrs (prevAttrs: {
    passthru = removeAttrs (prevAttrs.passthru or {}) ["updateScript"];
  });
  tes3mp-corescripts = pkgs.callPackage ./tes3mp/corescripts.nix {};

  hlsdk-portable = pkgs.callPackage ./hlsdk-portable/package.nix {};
  hlsdk-portable-bshift = pkgs.callPackage ./hlsdk-portable/mods/bshift.nix {};
  hlsdk-portable-opfor = pkgs.callPackage ./hlsdk-portable/mods/opfor.nix {};
  hlsdk-portable-theyhunger = pkgs.callPackage ./hlsdk-portable/mods/theyhunger.nix {};

  xash3d-fwgs = pkgs.callPackage ./xash3d-fwgs/package.nix {};
  xash-dedicated = (pkgs.callPackage ./xash3d-fwgs/package.nix {buildServer = true;}).overrideAttrs (prevAttrs: {
    passthru = removeAttrs (prevAttrs.passthru or {}) ["updateScript"];
  });

  zsh-helix = pkgs.callPackage ./zsh-helix/package.nix {};

  savesync = pkgs.callPackage ./savesync/package.nix {};
  savesync-server = pkgs.callPackage ./savesync/server.nix {};

  airpods-battery = pkgs.callPackage ./airpods-battery/package.nix {};
}
