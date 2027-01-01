{
  lib,
  pkgs,
  ...
}: let
  inherit (pkgs.stdenv.hostPlatform) isLinux isDarwin;

  mkSohGame = {
    appName,
    pname,
  }: {
    wrap = {
      enable = true;
      inherit pname;
    };
    roots.data = {
      path =
        if isDarwin
        then "~/Library/Application Support/com.shipofharkinian.${appName}"
        else "\${XDG_DATA_HOME}/${appName}";
      include = [
        "Save/**/*"
        "Randomizer/**/*"
      ];
      exclude = ["*.bak"];
    };
  };

  mkDusklightGame = {
    appName,
    extraInclude ? [],
    extraExclude ? [],
  }: {
    wrap.enable = true;
    roots.data = {
      path =
        if isDarwin
        then "~/Library/Application Support/TwilitRealm/${appName}"
        else "\${XDG_DATA_HOME}/TwilitRealm/${appName}";
      include =
        [
          "USA/**/*"
          "EUR/**/*"
          "JPN/**/*"
          "mod_data/**/*"
          "achievements.json"
        ]
        ++ extraInclude;
      exclude = ["*.bak"] ++ extraExclude;
    };
  };
in {
  my.savesync.games =
    {
      openmw = {
        wrap = {
          enable = true;
          binaries = ["openmw"];
        };
        roots.saves = {
          path =
            if isDarwin
            then "~/Library/Application Support/openmw/saves"
            else "\${XDG_DATA_HOME}/openmw/saves";
          include = ["**/*"];
        };
      };

      # Separate game_ids per fork/revision so incompatible save formats never mix.
      soh = mkSohGame {
        appName = "soh";
        pname = "shipwright";
      };
      soh-stable = mkSohGame {
        appName = "soh-stable";
        pname = "shipwright-stable";
      };
      soh-ap = mkSohGame {
        appName = "soh-ap";
        pname = "shipwright-ap";
      };

      "2ship" = {
        wrap = {
          enable = true;
          pname = "2ship2harkinian";
        };
        roots.data = {
          path =
            if isDarwin
            then "~/Library/Application Support/com.2ship2harkinian.2s2h"
            else "\${XDG_DATA_HOME}/2ship";
          include = [
            "saves/**/*"
            "randomizer/**/*"
          ];
          exclude = ["*.bak"];
        };
      };

      dusklight = mkDusklightGame {appName = "Dusklight";};
      dusklight-ap = mkDusklightGame {
        appName = "DusklightArchipelago";
        extraInclude = ["randomizer/**/*"];
        extraExclude = ["randomizer/ap_uuid.dat"];
      };
    }
    // lib.optionalAttrs isLinux {
      oblivion = {
        rulesVersion = 2;
        roots.saves = {
          steamAppId = 22330;
          subpath = "pfx/drive_c/users/steamuser/Documents/My Games/Oblivion/Saves";
          include = ["**/*"];
          exclude = [
            "*.bak"
            "*.tmp"
            "Bash/**"
            "steam_autocloud.vdf"
          ];
        };
      };

      dark-souls-2-sotfs = {
        roots.saves = {
          steamAppId = 335300;
          subpath = "pfx/drive_c/users/steamuser/AppData/Roaming/DarkSoulsII";
          include = [
            "*/DS2SOFS*.sl2"
            "*/DS2SOFS*.co2"
          ];
        };
      };

      zelda64recomp = {
        wrap.enable = true;
        roots.saves = {
          path = "\${XDG_CONFIG_HOME}/Zelda64Recompiled/saves";
          include = ["**/*"];
          exclude = ["*.bak"];
        };
      };

      rpcs3 = {
        wrap.enable = true;
        roots.home = {
          path = "\${XDG_CONFIG_HOME}/rpcs3/dev_hdd0/home";
          include = [
            "*/savedata/**/*"
            "*/trophy/**/*"
          ];
        };
      };
    };
}
