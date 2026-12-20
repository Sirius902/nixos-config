{
  lib,
  stdenv,
  stdenvNoCC,
  fetchurl,
  autoPatchelfHook,
  cairo,
  copyDesktopItems,
  dbus,
  dpkg,
  gdk-pixbuf,
  glib,
  glib-networking,
  gst_all_1,
  gtk3,
  libayatana-appindicator,
  libsoup_3,
  makeDesktopItem,
  udev,
  undmg,
  webkitgtk_4_1,
  wrapGAppsHook3,
}: let
  sources = lib.importJSON ./sources.json;
  inherit (stdenvNoCC.hostPlatform) isDarwin isLinux system;
in
  stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "keymapp";
    inherit (sources) version;

    src = fetchurl (
      sources.platforms.${system}
        or (throw "Unsupported system: ${system}")
    );

    strictDeps = true;
    __structuredAttrs = true;
    dontConfigure = true;
    dontBuild = true;
    dontStrip = true;

    sourceRoot =
      if isDarwin
      then "."
      else "root";

    nativeBuildInputs =
      lib.optionals isDarwin [
        undmg
      ]
      ++ lib.optionals isLinux [
        autoPatchelfHook
        copyDesktopItems
        dpkg
        wrapGAppsHook3
      ];

    buildInputs = lib.optionals isLinux [
      cairo
      dbus
      gdk-pixbuf
      glib
      glib-networking
      gst_all_1.gstreamer
      gst_all_1.gst-plugins-base
      gst_all_1.gst-plugins-good
      gst_all_1.gst-plugins-bad
      gtk3
      libsoup_3
      stdenv.cc.cc.lib
      udev
      webkitgtk_4_1
    ];

    # Tray icon support dlopens libayatana-appindicator3.so.1 at runtime.
    runtimeDependencies = lib.optionals isLinux [
      (lib.getLib libayatana-appindicator)
    ];

    installPhase =
      if isDarwin
      then ''
        runHook preInstall

        mkdir -p "$out/Applications"
        mv Keymapp.app "$out/Applications/"

        runHook postInstall
      ''
      else ''
        runHook preInstall

        install -Dm755 usr/bin/keymapp "$out/bin/keymapp"
        install -Dm644 usr/lib/Keymapp/gstreamer-1.0/libgsttauriasset.so \
          "$out/lib/Keymapp/gstreamer-1.0/libgsttauriasset.so"
        mkdir -p "$out/share"
        cp -r usr/share/icons "$out/share/"

        runHook postInstall
      '';

    desktopItems = lib.optionals isLinux [
      (makeDesktopItem {
        name = "keymapp";
        icon = "keymapp";
        desktopName = "Keymapp";
        comment = finalAttrs.meta.description;
        categories = [
          "Settings"
          "HardwareSettings"
        ];
        exec = "keymapp %U";
        startupWMClass = "keymapp";
        mimeTypes = ["x-scheme-handler/keymapp"];
      })
    ];

    passthru.updateScript = ./update.sh;

    meta =
      {
        description = "Companion app for ZSA keyboards";
        homepage = "https://www.zsa.io/flash";
        changelog = "https://downloads.zsa.io/keymapp/${finalAttrs.version}/";
        license = lib.licenses.unfree;
        sourceProvenance = [lib.sourceTypes.binaryNativeCode];
        maintainers = with lib.maintainers; [sirius902];
        platforms = builtins.attrNames sources.platforms;
      }
      // lib.optionalAttrs isLinux {
        mainProgram = "keymapp";
      }
      // lib.optionalAttrs isDarwin {
        mainDarwinApp = "Keymapp.app";
      };
  })
