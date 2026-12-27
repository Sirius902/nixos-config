{
  inputs,
  lib,
  pkgs,
  ...
}: let
  pkgsX86 = import inputs.aurora.inputs.nixpkgs {
    system = "x86_64-linux";
    config.allowUnfree = true;
  };

  # Read upstream metadata/targetPkgs only; discordMeta itself is never built,
  # so unpacking and auto-patchelf run natively on aarch64-linux without binfmt.
  discordMeta = pkgsX86.discord-canary.override {useFHSEnv = false;};
  inherit (discordMeta) source version;

  distroSrc = pkgs.fetchurl {inherit (source.distro) url hash;};
  moduleSrcs = lib.mapAttrs (_: mod: pkgs.fetchurl {inherit (mod) url hash;}) source.modules;
  moduleManifest = builtins.toJSON (
    lib.mapAttrs (_: mod: {installedVersion = mod.version;}) source.modules
  );

  x86LibPackages =
    (discordMeta.targetPkgs pkgsX86)
    ++ (with pkgsX86; [
      elfutils
      libdisplay-info
      libxshmfence
      libxxf86vm
      nss
      vulkan-loader
      zlib
      zstd
    ]);
  x86LibDirs = lib.unique (map (p: "${lib.getLib p}/lib") x86LibPackages);
  x86LibPath = lib.concatStringsSep ":" x86LibDirs;

  # Patching the ELF disables Krisp's integrity check (same as nixpkgs'
  # useFHSEnv = false), avoiding a bubblewrap FHS chroot inside FEX.
  discordUnpacked = pkgs.stdenvNoCC.mkDerivation {
    pname = "discord-canary-fex-unpacked";
    inherit version;

    nativeBuildInputs = [
      pkgs.auto-patchelf
      pkgs.brotli
      pkgs.jq
    ];

    dontUnpack = true;
    dontStrip = true;
    dontPatchELF = true;

    installPhase = ''
      runHook preInstall

      mkdir -p $out/opt/DiscordCanary
      brotli -d < ${distroSrc} | tar xf - --strip-components=1 -C $out/opt/DiscordCanary
      chmod +x $out/opt/DiscordCanary/DiscordCanary

      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (name: src: ''
          mkdir -p $out/opt/DiscordCanary/modules/${name}
          brotli -d < ${src} | tar xf - --strip-components=1 -C $out/opt/DiscordCanary/modules/${name}
        '')
        moduleSrcs
      )}
      printf '%s\n' ${lib.escapeShellArg moduleManifest} > $out/opt/DiscordCanary/modules/installed.json
      mkdir -p $out/opt/DiscordCanary/modules/{pending,discord_krisp/KMS/logs}

      jq --arg root "$out/opt/DiscordCanary/modules" \
        '. + { disableUpdater: true, localModulesRoot: $root }' \
        $out/opt/DiscordCanary/resources/build_info.json > build_info.json
      install -m444 build_info.json $out/opt/DiscordCanary/resources/build_info.json

      mv $out/opt/DiscordCanary/resources/app.asar $out/opt/DiscordCanary/resources/_app.asar
      mkdir -p $out/opt/DiscordCanary/resources/app
      printf '%s\n' '{"name":"discord","main":"injector.js","private":true}' \
        > $out/opt/DiscordCanary/resources/app/package.json
      printf 'require(%s).inject(require("path").join(__dirname, "../_app.asar"));\n' \
        ${lib.escapeShellArg (builtins.toJSON "${pkgs.moonlight}/injector.js")} \
        > $out/opt/DiscordCanary/resources/app/injector.js

      lib_dirs=("$out/opt/DiscordCanary")
      for dir in ${lib.escapeShellArgs x86LibDirs}; do
        if [ -d "$dir" ]; then
          lib_dirs+=("$dir")
        fi
      done

      NIX_BINTOOLS=${lib.escapeShellArg "${pkgsX86.stdenv.cc.bintools}"} \
        auto-patchelf \
          --paths "$out/opt/DiscordCanary" \
          --libs "''${lib_dirs[@]}" \
          --ignore-missing libssl.so.1.1 libcrypto.so.1.1

      runHook postInstall
    '';
  };

  # aurora-fex-mesa manifests target /usr/lib64 inside an FHS guest rootfs;
  # rewrite them to store paths so they load cleanly with FEX_ROOTFS="".
  fexMesaManifests = pkgs.runCommand "aurora-fex-mesa-manifests" {} ''
    shopt -s nullglob
    mkdir -p $out/icd.d $out/egl_vendor.d

    icds=(${pkgs.aurora-fex-mesa}/usr/share/vulkan/icd.d/*_icd.x86_64.json)
    [ "''${#icds[@]}" -gt 0 ] || { echo "error: no x86_64 Vulkan ICD manifests in aurora-fex-mesa" >&2; exit 1; }
    for f in "''${icds[@]}"; do
      out_f="$out/icd.d/$(basename "$f")"
      sed 's|"/usr/lib64/|"${pkgs.aurora-fex-mesa}/usr/lib64/|g' "$f" > "$out_f"
      grep -Fq "${pkgs.aurora-fex-mesa}/usr/lib64/" "$out_f"
    done

    egls=(${pkgs.aurora-fex-mesa}/usr/share/glvnd/egl_vendor.d/*.json)
    [ "''${#egls[@]}" -gt 0 ] || { echo "error: no EGL vendor manifests in aurora-fex-mesa" >&2; exit 1; }
    for f in "''${egls[@]}"; do
      out_f="$out/egl_vendor.d/$(basename "$f")"
      sed 's|"libEGL_mesa\.so\.0"|"${pkgs.aurora-fex-mesa}/usr/lib64/libEGL_mesa.so.0"|g' "$f" > "$out_f"
      grep -Fq "${pkgs.aurora-fex-mesa}/usr/lib64/libEGL_mesa.so.0" "$out_f"
    done
  '';

  # Strip x86_64 graphics, GTK, and FEX variables before launching native
  # ARM64 handlers (e.g. Firefox) when Discord opens external links.
  xdgOpenShim = pkgs.writeShellScriptBin "xdg-open" ''
    unset LD_LIBRARY_PATH LIBGL_DRIVERS_PATH __EGL_VENDOR_LIBRARY_DIRS \
      GBM_BACKENDS_PATH VK_DRIVER_FILES VK_ICD_FILENAMES VK_ADD_DRIVER_FILES \
      GDK_PIXBUF_MODULE_FILE GIO_EXTRA_MODULES FEX_ROOTFS
    exec ${pkgs.xdg-utils}/bin/xdg-open "$@"
  '';

  desktopItem = pkgs.makeDesktopItem {
    name = "discord-canary";
    desktopName = "Discord (Canary)";
    genericName = "Instant Messenger";
    comment = discordMeta.meta.description;
    exec = "DiscordCanary --url -- %u";
    icon = "discord-canary";
    categories = ["Network" "InstantMessaging"];
    mimeTypes = ["x-scheme-handler/discord"];
    startupWMClass = "discord";
  };

  launcher = pkgs.writeShellScript "discord-canary-fex" ''
    set -euo pipefail

    export PATH="${xdgOpenShim}/bin''${PATH:+:$PATH}"
    export FEX_ROOTFS=""
    export LIBGL_DRIVERS_PATH="${pkgs.aurora-fex-mesa}/usr/lib64/dri"
    export GBM_BACKENDS_PATH="${pkgs.aurora-fex-mesa}/usr/lib64/gbm"
    export __EGL_VENDOR_LIBRARY_DIRS="${fexMesaManifests}/egl_vendor.d"

    shopt -s nullglob
    vk_icds=""
    for f in ${fexMesaManifests}/icd.d/*.json; do
      vk_icds="''${vk_icds:+$vk_icds:}$f"
    done
    export VK_DRIVER_FILES="$vk_icds"

    export LD_LIBRARY_PATH="${pkgs.aurora-fex-mesa}/usr/lib64:${discordUnpacked}/opt/DiscordCanary:${x86LibPath}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    export XDG_DATA_DIRS="${pkgsX86.gsettings-desktop-schemas}/share/gsettings-schemas/${pkgsX86.gsettings-desktop-schemas.name}:${pkgsX86.gtk3}/share/gsettings-schemas/${pkgsX86.gtk3.name}''${XDG_DATA_DIRS:+:$XDG_DATA_DIRS}"
    export GDK_PIXBUF_MODULE_FILE="${pkgsX86.gdk-pixbuf.out}/${pkgsX86.gdk-pixbuf.moduleDir}/../loaders.cache"
    export GIO_EXTRA_MODULES="${pkgsX86.dconf.lib}/lib/gio/modules"

    flags=()
    if [ -n "''${NIXOS_OZONE_WL:-}" ] && [ -n "''${WAYLAND_DISPLAY:-}" ]; then
      flags+=(
        --ozone-platform=wayland
        --enable-features=WaylandWindowDecorations
        --enable-wayland-ime=true
      )
    fi

    exec ${pkgs.fex}/bin/FEXInterpreter ${discordUnpacked}/opt/DiscordCanary/DiscordCanary "''${flags[@]}" "$@"
  '';

  discordCanaryFex = pkgs.runCommand "discord-canary-fex-${version}" {} ''
    mkdir -p $out/bin $out/share/applications $out/share/icons/hicolor/256x256/apps
    ln -s ${launcher} $out/bin/DiscordCanary
    ln -s DiscordCanary $out/bin/discordcanary
    ln -s DiscordCanary $out/bin/discord-canary
    ln -s ${desktopItem}/share/applications/discord-canary.desktop $out/share/applications/discord-canary.desktop
    ln -s ${discordUnpacked}/opt/DiscordCanary/discord.png $out/share/icons/hicolor/256x256/apps/discord-canary.png
  '';
in {
  home-manager.users.chris.home.packages = [discordCanaryFex];
}
