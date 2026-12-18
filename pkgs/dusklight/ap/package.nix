{
  dusklight,
  fetchFromGitHub,
  lib,
  nix-update-script,
  openssl,
  stdenv,
  zlib,
}: let
  base64pp-src = fetchFromGitHub {
    owner = "matheusgomes28";
    repo = "base64pp";
    tag = "v0.2.0-rc0";
    hash = "sha256-DYdnjbdZmQFOizg2SwAu35kWA0F72tE6ywe00azlqxk=";
  };

  battery-embed-src = fetchFromGitHub {
    owner = "batterycenter";
    repo = "embed";
    rev = "fdbae3fa33e96824726b68d9a8f64ba6be3833c6";
    hash = "sha256-yCLADGd8VITzIWr3aEt+jrzUDAKTk3YljNOuToK1zio=";
  };

  yaml-cpp-src = fetchFromGitHub {
    owner = "jbeder";
    repo = "yaml-cpp";
    tag = "yaml-cpp-0.9.0";
    hash = "sha256-+FOsPQY44h1g9tEw3O281LkiYKXdW2jnFKw+oTRkhGw=";
  };

  apcpp-src = fetchFromGitHub {
    owner = "CraftyBoss";
    repo = "APCpp";
    rev = "2d92f758269bbedaa2ec01c81b18224d2dfd2520";
    hash = "sha256-FRRxoxFQoFOpuFpUVjJybByrFjuIP+9A3QQkfEB09QE=";
    fetchSubmodules = true;
  };
in
  (dusklight.override {
    dawnVersion = "v20260618.032059";
    dawnHashes = {
      darwin = "sha256-HT+qtlLaSHyoXPrUcXgcTGa877X5YfzbxRD4bJb7i1Y=";
      linux = "sha256-GFSd573b+VQx/VmFdNQgWDd0V9ayQlcw0Zuopke12ak=";
    };
    nodVersion = "v2.0.0-alpha.10";
    nodHashes = {
      darwin = "sha256-8ZEejxksVgShNKUVRCBYaLOp9x/qOC9pAeVrElQUGUk=";
      linux = "sha256-FVQWECVA2gWdc+n5OQ/Tvwn8z0qdgjSd1WlFt5HKOec=";
    };
    nodSrcHash = "sha256-r8qDlOVxv5iKiFjJQrcBuL9HVoOM3yEjRVnQIMqaICs=";
    nodCargoHash = "sha256-ttn/on9iaWbRVf1DJXlBtweEyuLS4PBIIJbOF6+cNIY=";
    symgenVersion = null;
    funchookVersion = null;
    rmluiUrl = "https://github.com/mikke89/RmlUi/archive/f9b8c9e2935d5df2c7dff2c190d3968e99b0c3dc.tar.gz";
    rmluiHash = "sha256-g4O/JZUrrcseOz8o2QJRt+2CeuiLnVeuDJc906xvuIg=";
    tracyUrl = "https://github.com/wolfpld/tracy/archive/6789e7d6f9a65ec98926b602097a33a9676d2606.tar.gz";
    tracyHash = "sha256-Xxyd7G/mnXEPpN+ehmwl0AkAhS3CwObpJNDgcqbdUJg=";
    hasInTreeMods = false;
    hasBorealis = false;
  })
  .overrideAttrs (finalAttrs: prevAttrs: {
    pname = "dusklight-ap";
    version = "0-unstable-2026-07-02";
    src = prevAttrs.src.override {
      rev = "589c6675fe419901782b43527bfcb11fb5808352";
      hash = "sha256-Bu6AQjIR3o79kRQERucUt5OVv33GV4N1d8hb67TaN1M=";
    };

    patches = (prevAttrs.patches or []) ++ [./fix-ap-seed-name-race.patch];

    # APCpp's IXWebSocket needs TLS (OpenSSL) and zlib; jsoncpp is built from
    # APCpp's bundled submodule (see BUNDLED_JSONCPP below).
    buildInputs =
      prevAttrs.buildInputs
      ++ [
        openssl
        zlib
      ];

    postPatch =
      (prevAttrs.postPatch or "")
      + ''
        # Store data under TwilitRealm/DusklightArchipelago.
        substituteInPlace include/dusk/app_info.hpp \
          --replace-fail 'AppName = "Dusklight"' 'AppName = "DusklightArchipelago"' \
          --replace-fail 'LegacyAppName = "Dusk"' 'LegacyAppName = "DusklightArchipelago"'
        substituteInPlace CMakeLists.txt \
          --replace-fail 'set(DUSK_BUNDLE_NAME Dusklight)' 'set(DUSK_BUNDLE_NAME "Dusklight (Archipelago)")' \
          --replace-fail 'set(DUSK_BUNDLE_IDENTIFIER dev.twilitrealm.dusk)' 'set(DUSK_BUNDLE_IDENTIFIER dev.twilitrealm.dusk-ap)'
      '';

    preConfigure =
      (prevAttrs.preConfigure or "")
      + ''
        cp -r --no-preserve=mode ${base64pp-src} base64pp-src
        cmakeFlags+=("-DFETCHCONTENT_SOURCE_DIR_BASE64PP=$PWD/base64pp-src")

        # APCpp defines its library as SHARED, but it is never installed into
        # $out, so link it statically into the dusklight-ap binary instead.
        cp -r --no-preserve=mode ${apcpp-src} APCpp-src
        substituteInPlace APCpp-src/CMakeLists.txt \
          --replace-fail "add_library(APCpp SHARED" "add_library(APCpp STATIC"
        # Uses va_start/va_copy/va_end without including <cstdarg>.
        sed -i '1i #include <cstdarg>' APCpp-src/Archipelago.cpp
        cmakeFlags+=("-DFETCHCONTENT_SOURCE_DIR_APCPP=$PWD/APCpp-src")
      '';

    cmakeFlags =
      prevAttrs.cmakeFlags
      ++ [
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_BATTERY-EMBED" "${battery-embed-src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_YAML-CPP" "${yaml-cpp-src}")
        (lib.cmakeBool "BUNDLED_JSONCPP" true)
      ];

    postInstall =
      (prevAttrs.postInstall or "")
      + lib.optionalString stdenv.hostPlatform.isLinux ''
        mv $out/share/${finalAttrs.pname}/dusklight $out/share/${finalAttrs.pname}/dusklight-ap
        rm $out/bin/dusklight
        ln -s $out/share/${finalAttrs.pname}/dusklight-ap $out/bin/dusklight-ap

        mv $out/share/applications/dev.twilitrealm.dusk.desktop \
         $out/share/applications/dev.twilitrealm.dusk-ap.desktop

        for f in $out/share/icons/hicolor/*/apps/*dusk.png; do
          mv "$f" "''${f%dusk.png}dusk-ap.png"
        done

        substituteInPlace $out/share/applications/dev.twilitrealm.dusk-ap.desktop \
          --replace-fail "Exec=dusklight" "Exec=dusklight-ap" \
          --replace-fail "''\nName=Dusklight''\n" "''\nName=Dusklight (Archipelago)''\n" \
          --replace-fail "Icon=dev.twilitrealm.dusk" "Icon=dev.twilitrealm.dusk-ap"
      ''
      + lib.optionalString stdenv.hostPlatform.isDarwin ''
        mv $out/Applications/Dusklight.app $out/Applications/DusklightArchipelago.app
        rm $out/bin/dusklight
        ln -s $out/Applications/DusklightArchipelago.app/Contents/MacOS/Dusklight $out/bin/dusklight-ap
      '';

    passthru =
      (prevAttrs.passthru or {})
      // {
        updateScript = nix-update-script {
          extraArgs = [
            "--version=branch=rando-archi-old"
            "--version-regex=(0-unstable-.*)"
          ];
        };
      };

    meta =
      prevAttrs.meta
      // {mainProgram = "dusklight-ap";}
      // lib.optionalAttrs stdenv.hostPlatform.isDarwin {
        mainDarwinApp = "DusklightArchipelago.app";
      };
  })
