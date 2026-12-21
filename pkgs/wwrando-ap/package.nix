{
  wwrando,
  fetchFromGitHub,
  python3,
  imagemagick,
  nix-update-script,
}: let
  gclib = python3.pkgs.callPackage ./python-modules/gclib {};
in
  wwrando.overrideAttrs (finalAttrs: prevAttrs: {
    pname = "wwrando-ap";
    version = "2.5.2";
    src = fetchFromGitHub {
      owner = "tanjo3";
      repo = "wwrando";
      tag = "ap_${finalAttrs.version}";
      forceFetchGit = true;
      postCheckout = ''
        git -C "$out" rev-parse HEAD:gclib > "$out/.gclib-rev"
      '';
      hash = "sha256-G/BWl6TPSknfEPGcqFDkr+5lU5TBvpWgLjNsmTbJwwU=";
    };

    patches = [];

    pythonEnv = python3.withPackages (ps:
      (with ps; [
        appdirs
        certifi
        pillow
        pyside6
        qtpy
        ruamel-yaml
        tqdm
      ])
      ++ [gclib]);

    requirementsHash = "6e128755c71748172a98298f3d7be056fdd38c03d2c85be27c341e9eca95bb73";

    postPatch =
      prevAttrs.postPatch
      + ''
        actualGclibRev=$(cat .gclib-rev)
        if [[ "$actualGclibRev" != "${gclib.src.rev}" ]]; then
          echo "error: gclib submodule changed upstream (expected ${gclib.src.rev}, got $actualGclibRev)" >&2
          echo "update python-modules/gclib/default.nix to match" >&2
          exit 1
        fi

        substituteInPlace options/base_options.py \
          --replace-fail \
          "from dataclasses import fields, MISSING, Field, _recursive_repr, _FIELDS, _FIELD, asdict" \
          "from dataclasses import fields, MISSING, Field, _FIELDS, _FIELD, asdict; from reprlib import recursive_repr; _recursive_repr = recursive_repr()" \
          --replace-fail \
          "hash=None, compare=True, metadata=None, kw_only=True)" \
          "hash=None, compare=True, metadata=None, kw_only=True, doc=None)"
      '';

    prunePaths =
      prevAttrs.prunePaths
      + " "
      + toString [
        ".gclib-rev"
        "docs"
        "gclib"
        "mkdocs-gh-pages.yml"
        "mkdocs.yml"
        "pyrightconfig.json"
        "pytest.ini"
        "requirements_qt5.txt"
        "requirements_qt5_full.txt"
        "test"
      ];

    nativeBuildInputs = prevAttrs.nativeBuildInputs ++ [imagemagick];

    installIcon = ''
      mkdir -p $out/share/icons/hicolor
      frames=$(magick identify -format "%[scene] %[width] %[height]\n" assets/icon.ico)
      while read -r scene width height; do
        mkdir -p $out/share/icons/hicolor/''${width}x''${height}/apps
        magick "assets/icon.ico[$scene]" \
               $out/share/icons/hicolor/''${width}x''${height}/apps/${finalAttrs.pname}.png
      done <<< "$frames"
    '';

    desktopItem = prevAttrs.desktopItem.override {
      desktopName = "Wind Waker Randomizer (Archipelago)";
    };

    passthru =
      (prevAttrs.passthru or {})
      // {
        updateScript = nix-update-script {
          extraArgs = ["--version-regex=ap_(.*)"];
        };
      };

    meta =
      prevAttrs.meta
      // {
        homepage = "https://github.com/tanjo3/wwrando";
        changelog = "https://github.com/tanjo3/wwrando/releases/tag/ap_${finalAttrs.version}";
      };
  })
