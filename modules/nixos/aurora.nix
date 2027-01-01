{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: {
  imports = [./mic-processing.nix];

  aurora = {
    desktop = lib.mkDefault "minimal";
    diag.enable = lib.mkDefault true;
    flatpak.enable = lib.mkDefault false;
    openssh.startAtBoot = lib.mkDefault true;
    # FUTURE(Sirius902) Keep plain LUKS2 passphrase unlock until upstream
    # Aurora Secure Boot matures enough to pair `sepLuks.initrd.enable = true`
    # with an enforcing Stage 1 and `sepLuks.bootChain = "require"`.
    sepLuks.enable = lib.mkDefault true;
  };

  # Override Aurora's boot-splash.nix mkDefault values while staying host-overridable.
  boot.loader = {
    grub.configurationLimit = lib.mkDefault 25;
    grub.timeoutStyle = lib.mkOverride 900 "menu";
    timeout = lib.mkOverride 900 3;
  };

  # Override Aurora's gamemode.nix mkDefault (false when aurora.desktop == "minimal").
  programs.gamemode.enable = lib.mkIf (config.my.gaming.enable or false) (lib.mkOverride 900 true);

  # speakerguardd-v2 locks the speaker driver at quantum 512 and 99-asahi.conf
  # clamps PipeWire to e-cores (uclamp.max = 128), causing echo-cancel (480)
  # errors and DeepFilterNet RTF underruns; sgv2.mic.<board> runs Apple's
  # 3-mic beamforming directly.
  my.micProcessing.enable = lib.mkOverride 900 false;

  # TODO(Sirius902) Drop once WirePlumber's node/audio-group.lua propagates
  # audio.channels and audio.position; without them, Steam's pw-audio-namespace
  # loopback initializes as 2 UNK channels and zeroes FC/LFE/RL/RR/SL/SR on
  # Aurora's 7.1 sgv2.voicing.* speaker sinks.
  services.pipewire.wireplumber.extraConfig."99-disable-audio-group" = lib.mkIf config.services.pipewire.wireplumber.enable {
    "wireplumber.profiles" = {
      main = {
        "node.audio-group" = "disabled";
        "hooks.linking.target.find-audio-group" = "disabled";
      };
      policy = {
        "node.audio-group" = "disabled";
        "hooks.linking.target.find-audio-group" = "disabled";
      };
    };
  };

  # TODO(Sirius902) Drop once upstream aurora-m5-platform-config stops setting
  # HandleLidSwitchDocked=suspend
  # (https://github.com/aurora-silicon/fedora-aurora/issues/1270).
  environment.etc."systemd/logind.conf.d/99-clamshell.conf".text = ''
    [Login]
    HandleLidSwitchDocked=ignore
  '';

  # TODO(Sirius902) Drop once upstream nixos-aurora sets DefaultDependencies=no
  # and Wants=cryptsetup-pre.target on initrd aurora-vendor-firmware; without
  # them it waits on basic.target (after cryptsetup) and leaves blacklisted
  # dockchannel-hid unloaded at the LUKS2 prompt.
  boot.initrd.systemd.services.aurora-vendor-firmware = {
    unitConfig.DefaultDependencies = false;
    after = ["systemd-modules-load.service"];
    wants = lib.mkIf (config.boot.initrd.luks.devices != {}) ["cryptsetup-pre.target"];
    wantedBy = ["sysinit.target"];
    before = ["shutdown.target"];
    conflicts = ["shutdown.target"];
    serviceConfig.RemainAfterExit = true;
  };

  # Compositors launched via greetd lack camera-notch safe-area insets (unlike
  # GNOME's aurora-topbar); keep the display below the notch unless overridden
  # via `aurora-control notch on`.
  systemd.services.greetd = lib.mkIf config.services.greetd.enable {
    serviceConfig.ExecStartPre = lib.mkAfter [
      "-+${pkgs.writeShellScript "aurora-greetd-notch" ''
        if [ "$(${pkgs.coreutils}/bin/cat /var/lib/aurora/control/notch 2>/dev/null)" = shown ]; then
          exit 0
        fi
        for f in /sys/class/drm/card*-eDP-*/notch; do
          [ -r "$f" ] || continue
          if [ "$(${pkgs.coreutils}/bin/cat "$f" 2>/dev/null)" = shown ]; then
            echo hidden > "$f"
          fi
        done
      ''}"
    ];
  };

  # Mirror aurora.sep's sudo/polkit Touch ID and password re-arm stack on doas.
  security.pam.services.doas = lib.mkIf config.security.doas.enable (
    let
      unix = config.security.pam.services.doas.rules.auth.unix;
    in {
      fprintAuth = true;
      rules.auth = {
        unix.control = lib.mkForce "[success=ok new_authtok_reqd=ok default=2]";
        aurora-touchid-rearm = {
          inherit (unix) enable;
          order = unix.order + 1;
          control = "optional";
          modulePath = "${pkgs.aurora-touchid-rearm}/lib/security/pam_aurora_touchid.so";
        };
        aurora-touchid-rearm-done = {
          inherit (unix) enable;
          order = unix.order + 2;
          control = "sufficient";
          modulePath = "${pkgs.pam}/lib/security/pam_permit.so";
        };
      };
    }
  );

  # Run steam-run / steam-run-free under 4 KiB userpages without rebuilding
  # Aurora's cached steam derivation; mkAfter ensures this runs after Aurora's overlay.
  #
  # TODO(Sirius902) Drop the aurora-proton winedmo.dll overlay once upstream
  # aurora-proton advances past GE-Proton11-9 (fixes the DirectShow MP3 cleanup
  # lock-order deadlock and seek rewind hang;
  # https://github.com/GloriousEggroll/proton-ge-custom/issues/865).
  #
  # TODO(Sirius902) Drop the aurora-proton fexWine patch once upstream
  # aurora-silicon/fex guards Headers.empty() in X87StackOptimizationPass.
  nixpkgs.overlays = lib.mkAfter [
    (final: prev: let
      auroraProtonPin = builtins.fromJSON (builtins.readFile "${inputs.aurora}/pkgs/proton/sources.json");
      protonSource = name: final.fetchurl auroraProtonPin.archives.${name};

      patchedWinedmo = final.stdenv.mkDerivation {
        pname = "aurora-proton-winedmo";
        inherit (auroraProtonPin) version;
        src = protonSource "wine";

        nativeBuildInputs = [
          final.autoconf
          final.autoPatchelfHook
          final.bison
          final.flex
          final.perl
          final.pkg-config
          final.python3
          final.util-linux
        ];
        buildInputs = [
          final.ffmpeg-headless
          final.stdenv.cc.cc.lib
          final.zlib
        ];

        dontAutoPatchelf = true;
        dontStrip = true;
        hardeningDisable = ["all"];

        configurePhase = ''
          runHook preConfigure
          unset CFLAGS CXXFLAGS CPPFLAGS LDFLAGS
          export XDG_CACHE_HOME="$TMPDIR/cache"

          originalWineSource="$PWD"
          mkdir -p "$TMPDIR/ge/wine-staging"
          tar -xf ${protonSource "ge-source"} -C "$TMPDIR/ge" --strip-components=1
          tar -xf ${protonSource "wine-staging"} -C "$TMPDIR/ge/wine-staging" --strip-components=1
          rmdir "$TMPDIR/ge/wine" 2>/dev/null || true
          mv "$originalWineSource" "$TMPDIR/ge/wine"
          wineSource="$TMPDIR/ge/wine"
          cd "$wineSource"

          substituteInPlace "$TMPDIR/ge/wine-staging/patches/gitapply.sh" --replace-fail '|+|-' '|[+]|-'
          patchShebangs tools dlls/winevulkan "$TMPDIR/ge/wine-staging/staging" "$TMPDIR/ge/wine-staging/patches"
          (cd "$TMPDIR/ge/wineopenxr" && patch -Np1 < ../patches/wineopenxr/wineopenxr_decouple.patch)
          {
            head -n 14 "$TMPDIR/ge/patches/protonprep-valve-staging.sh"
            sed -n '/^### (2) WINE PATCHING ###/,/^### END WINE PATCHING ###/p' "$TMPDIR/ge/patches/protonprep-valve-staging.sh" |
              sed -e '/^[[:space:]]*git reset --hard HEAD/d' \
                  -e '/^[[:space:]]*git clean -xdf/d' \
                  -e 's|git revert --no-commit e813ca5771658b00875924ab88d525322e50d39f|patch -Rp1 < ${protonSource "restore-configure"}|'
          } > "$TMPDIR/ge/prepare-wine.sh"
          (cd "$TMPDIR/ge" && bash -e prepare-wine.sh)

          cd "$wineSource"
          patch -Np1 -F0 --no-backup-if-mismatch < ${../../patches/aurora-proton/winedmo-quartz-transform-lock-order.patch}
          patch -Np1 -F0 --no-backup-if-mismatch < ${../../patches/aurora-proton/winedmo-parser-rewind-after-delivery.patch}

          perl tools/make_requests
          perl tools/make_specfiles
          (cd dlls/winevulkan && python3 make_vulkan -x ${protonSource "vk-xml"} -X ${protonSource "video-xml"})
          autoreconf -if

          mingw="$TMPDIR/llvm-mingw"
          mkdir "$mingw"
          tar -xf ${protonSource "llvm-mingw"} --strip-components=1 -C "$mingw"
          patchShebangs --build "$mingw/bin"
          autoPatchelf --no-recurse "$mingw/bin" "$mingw/lib"
          export PATH="$mingw/bin:$PATH"

          mkdir build
          cd build
          ../configure --enable-archs=arm64ec,aarch64,i386,x86_64 \
            --with-mingw=clang --with-ffmpeg --disable-tests \
            --without-x --without-wayland --without-freetype
          runHook postConfigure
        '';

        buildPhase = ''
          runHook preBuild
          make -j "$NIX_BUILD_CORES" __tooldeps__
          make -j "$NIX_BUILD_CORES" \
            dlls/winedmo/aarch64-windows/winedmo.dll \
            dlls/winedmo/i386-windows/winedmo.dll \
            dlls/winedmo/x86_64-windows/winedmo.dll
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          for arch in aarch64-windows i386-windows x86_64-windows; do
            install -Dm444 "dlls/winedmo/$arch/winedmo.dll" "$out/lib/wine/$arch/winedmo.dll"
          done
          runHook postInstall
        '';
      };

      patchedFexWine = prev.aurora-proton.fexWine.overrideAttrs (old: {
        patchFlags = ["-p1" "-F0"];
        patches =
          (old.patches or [])
          ++ [../../patches/aurora-proton/fex-x87-empty-headers-loop.patch];
      });

      wrapSteamRun = pkg:
        final.symlinkJoin {
          name = "${pkg.name}-user4k";
          paths = [pkg];
          postBuild = ''
            rm "$out/bin/steam-run"
            ln -s ${final.writeShellScript "steam-run-user4k" ''
              exec ${lib.getExe final.aurora-userpages} 4k ${pkg}/bin/steam-run "$@"
            ''} "$out/bin/steam-run"
          '';
          inherit (pkg) meta passthru;
        };

      wrapSteam = steam:
        lib.extendDerivation true {
          run = wrapSteamRun steam.run;
          run-free = wrapSteamRun steam.run-free;
          override = args: wrapSteam (steam.override args);
        }
        steam;
    in
      lib.optionalAttrs prev.stdenv.hostPlatform.isAarch64 {
        aurora-proton = assert lib.assertMsg (auroraProtonPin.version == "11-9")
        "upstream aurora-proton moved to ${auroraProtonPin.version}; drop the winedmo.dll overlay if GE-Proton >= 11-12";
          final.stdenvNoCC.mkDerivation {
            inherit (prev.aurora-proton) pname version meta;
            dontUnpack = true;
            dontBuild = true;
            dontFixup = true;
            preferLocalBuild = true;
            allowSubstitutes = false;
            nativeBuildInputs = [final.binutils final.llvmPackages.llvm];

            installPhase = ''
              runHook preInstall
              mkdir -p "$out"
              cp -a --reflink=auto "${prev.aurora-proton}/." "$out/"

              expected=$(printf '%s\n' \
                "$out/files/lib/wine/aarch64-windows/winedmo.dll" \
                "$out/files/lib/wine/i386-windows/winedmo.dll" \
                "$out/files/lib/wine/x86_64-windows/winedmo.dll")
              actual=$(find "$out/files/lib/wine" -name winedmo.dll | sort)
              [ "$actual" = "$expected" ] || {
                echo "unexpected winedmo.dll layout in aurora-proton:" >&2
                diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") >&2
                exit 1
              }

              pe_signature() {
                local dll="$1"
                llvm-readobj --file-headers --coff-load-config "$dll" \
                  | grep -E '^[[:space:]]*(Machine:|CHPEMetadata \[|DynamicValueRelocTableOffset:)' \
                  | sed 's/DynamicValueRelocTableOffset: 0x0$/DynamicValueRelocTableOffset: ZERO/; s/DynamicValueRelocTableOffset: 0x[1-9a-fA-F].*/DynamicValueRelocTableOffset: NONZERO/'
                echo "--- EXPORTS ---"
                llvm-readobj --coff-exports "$dll" | grep -E '^[[:space:]]*Name:' | sort
                echo "--- IMPORTS ---"
                llvm-readobj --coff-imports "$dll" | grep -E '^[[:space:]]*Name:' | sort -u
              }

              elf_signature() {
                local so="$1"
                readelf --wide --file-header "$so" | grep -E 'Class:|Data:|Machine:'
                echo "--- EXPORTS ---"
                readelf --wide --dyn-syms "$so" | awk 'NF >= 8 && $5 == "GLOBAL" && $7 != "UND" {print $8}' | sort
                echo "--- DYNAMIC ---"
                readelf --wide --dynamic "$so" | grep -E '\((NEEDED|RPATH|RUNPATH)\)' | sed 's/^[^()]*//' | sort
              }

              for arch in aarch64-windows i386-windows x86_64-windows; do
                orig="${prev.aurora-proton}/files/lib/wine/$arch/winedmo.dll"
                patched="${patchedWinedmo}/lib/wine/$arch/winedmo.dll"
                diff -u <(pe_signature "$orig") <(pe_signature "$patched") || {
                  echo "PE ABI mismatch for $arch/winedmo.dll" >&2
                  exit 1
                }
                chmod u+w "$out/files/lib/wine/$arch" "$out/files/lib/wine/$arch/winedmo.dll"
                install -m444 "$patched" "$out/files/lib/wine/$arch/winedmo.dll"
              done

              for name in libarm64ecfex libwow64fex; do
                orig_dll="${prev.aurora-proton}/files/lib/wine/aarch64-windows/$name.dll"
                patched_dll="${patchedFexWine}/lib/wine/aarch64-windows/$name.dll"
                diff -u <(pe_signature "$orig_dll") <(pe_signature "$patched_dll") || {
                  echo "PE ABI mismatch for aarch64-windows/$name.dll" >&2
                  exit 1
                }
                chmod u+w "$out/files/lib/wine/aarch64-windows" "$out/files/lib/wine/aarch64-windows/$name.dll"
                install -m755 "$patched_dll" "$out/files/lib/wine/aarch64-windows/$name.dll"

                orig_so="${prev.aurora-proton}/files/lib/wine/aarch64-unix/$name.so"
                patched_so="${patchedFexWine}/lib/wine/aarch64-unix/$name.so"
                diff -u <(elf_signature "$orig_so") <(elf_signature "$patched_so") || {
                  echo "ELF ABI mismatch for aarch64-unix/$name.so" >&2
                  exit 1
                }
                chmod u+w "$out/files/lib/wine/aarch64-unix" "$out/files/lib/wine/aarch64-unix/$name.so"
                install -m755 "$patched_so" "$out/files/lib/wine/aarch64-unix/$name.so"
              done
              runHook postInstall
            '';

            passthru =
              (prev.aurora-proton.passthru or {})
              // {
                fexWine = patchedFexWine;
                winedmo = patchedWinedmo;
                unwrapped = prev.aurora-proton;
              };
          };
      }
      // {
        steam = wrapSteam prev.steam;
      })
  ];

  environment.systemPackages = [pkgs.fex];

  users.users.chris.extraGroups = [
    "accel"
    "sep-key"
  ];
}
