{inputs}: [
  # Merge repo-local maintainers into `lib.maintainers`. `lib` is an attribute
  # of the package set, so `callPackage` hands the extended one to every
  # `pkgs/*/package.nix` and entries read exactly as they would in nixpkgs.
  (_: prev: {
    lib = prev.lib.extend (_: libPrev: {
      maintainers = libPrev.maintainers // import ../maintainers/maintainer-list.nix;
    });
  })

  (import ./wrappers.nix)
  (import ../pkgs/overlay.nix)
  (import ./claude-code)
  (import ./graalvm-oracle)
  (import ./moonlight)

  inputs.ssnpkgs.overlays.antigravity-cli

  # Make NSO GameCube triggers digital for ship-like derivations.
  (final: prev:
    if prev.stdenv.hostPlatform.isLinux
    then
      # On Linux, set `SDL_GAMECONTROLLERCONFIG` to override the hidapi binding (setting it in sdl_gamecontrollerdb is not sufficient).
      prev.lib.mapAttrs (name: bin:
        prev.${name}.overrideAttrs (prevAttrs: {
          postFixup =
            (prevAttrs.postFixup or "")
            + ''
              wrapProgram ${bin} \
                --suffix SDL_GAMECONTROLLERCONFIG $'\n' \
                  "030046457e0500007320000001016800,Nintendo GameCube Controller,a:b0,b:b1,dpdown:h0.4,dpleft:h0.8,dpright:h0.2,dpup:h0.1,guide:b4,leftshoulder:b6,lefttrigger:b10,leftx:a0,lefty:a1,rightshoulder:b7,righttrigger:b11,rightx:a2,righty:a3,start:b5,x:b2,y:b3,misc1:b8,misc2:b9,hint:!SDL_GAMECONTROLLER_USE_GAMECUBE_LABELS:=1,"
            '';
        })) {
        shipwright = "$out/share/shipwright/soh.elf";
        shipwright_stable = "$out/share/shipwright-stable/soh.elf";
        shipwright-ap = "$out/share/shipwright-ap/soh.elf";
        _2ship2harkinian = "$out/share/2ship2harkinian/2s2h.elf";
        zelda64recomp = "$out/bin/Zelda64Recompiled";
      }
    else if prev.stdenv.hostPlatform.isDarwin
    then
      # On Darwin the hidapi driver isn't usable without entitlements so just treat it as a regular controller and init hid via a separate program.
      prev.lib.genAttrs ["shipwright" "shipwright_stable" "shipwright-ap" "_2ship2harkinian"] (
        name:
          prev.${name}.override {
            sdl_gamecontrollerdb = final.sdl_gamecontrollerdb.overrideAttrs (prevAttrs: {
              postInstall =
                (prevAttrs.postInstall or "")
                + ''
                  echo "030046457e0500007320000001010000,Nintendo GameCube Controller,crc:4546,platform:macOS,a:b1,b:b3,dpdown:b8,dpleft:b10,dpright:b9,dpup:b11,guide:b16,leftshoulder:b13,lefttrigger:b12,leftx:a0,lefty:a1~,misc1:b17,misc2:b20,rightshoulder:b5,righttrigger:b4,rightx:a2,righty:a3~,start:b6,x:b0,y:b2,hint:!SDL_GAMECONTROLLER_USE_GAMECUBE_LABELS:=1," >> $out/share/gamecontrollerdb.txt
                '';
            });
          }
      )
    else {})

  # Backs PrismLauncher's "Use system installation of GLFW" option.
  (_: prev: {
    glfw3-minecraft = prev.glfw3-minecraft.overrideAttrs (prevAttrs: {
      patches =
        (prevAttrs.patches or [])
        ++ [
          ../patches/glfw3-minecraft/wayland-fix-drag-and-drop-crash.patch
        ];
    });
  })

  (final: prev: {
    # An RLCraft mod fails to initialize without fontconfig in `LD_LIBRARY_PATH`.
    prismlauncher = prev.prismlauncher.override {additionalLibs = [final.fontconfig];};
  })

  (final: prev: {
    gamescope = prev.gamescope.overrideAttrs (prevAttrs: {
      version = "3.17.4";
      src = prevAttrs.src.override {
        hash = "sha256-mdW1r8axYUV5w8s7ylVIdu/aPxE6+o99KKgdNxqp4o8=";
      };

      patches =
        (prevAttrs.patches or [])
        ++ [
          (final.fetchpatch {
            name = "add-window-cycle.patch";
            url = "https://github.com/ValveSoftware/gamescope/compare/2cfb4803984e8e4144805b57ebb5d38ea42bec13...63f7c6a83dce250b518afcb769203df69577bced.diff";
            hash = "sha256-2vi5EoCKMaKY+UMIWy9CooeN5YM+aPKH2UUNutsxdtM=";
          })
          # TODO(Sirius902) Drop once upstream stops recording symless keycodes as held, or
          # stops losing their releases. One stale entry breaks exact-set matching for every
          # binding for the rest of the session -- gamescope's own and Steam's alike.
          (final.fetchpatch {
            name = "hotkey-fixes.patch";
            url = "https://github.com/ValveSoftware/gamescope/compare/496c33f005d0529942c0cde2fb62f426eb163ee3...3f95899b0786a69e76420a31c8c0410c2f9b1fe0.diff";
            hash = "sha256-x09eSB0mUiI0idRy97mSQGlLkDSB3LBAGj9J+shxOlM=";
          })
        ];

      # TODO(Sirius902) Drop once upstream disables -ffast-math or fixes Wayland blurriness.
      # https://github.com/ValveSoftware/gamescope/issues/1622
      env =
        (prevAttrs.env or {})
        // {
          NIX_CFLAGS_COMPILE = final.lib.concatStringsSep " " (
            final.lib.toList (prevAttrs.env.NIX_CFLAGS_COMPILE or []) ++ ["-fno-fast-math"]
          );
        };

      passthru =
        (prevAttrs.passthru or {})
        // {
          updateScript = final.nix-update-script {};
        };
    });

    gamescope-wsi =
      (final.gamescope.override {
        enableExecutable = false;
        enableWsi = true;
      }).overrideAttrs (prevAttrs: {
        passthru = removeAttrs (prevAttrs.passthru or {}) ["updateScript"];
      });
  })

  (final: prev: {
    mangohud = prev.mangohud.overrideAttrs (prevAttrs: {
      patches =
        (prevAttrs.patches or [])
        ++ [
          # Throttle mangoapp to one render per game frame https://github.com/flightlessmango/MangoHud/issues/2060
          (final.fetchpatch {
            name = "mangoapp-throttle-to-game-frames.patch";
            url = "https://github.com/flightlessmango/MangoHud/commit/2c1dc5283c045e9a7e424dc913fbafcdcc7e3be1.diff";
            hash = "sha256-+EIJ5Ci0wXYIu9+p92O9RyyKFI9f9LUNB7XAA48JtPs=";
          })
          ../patches/mangohud/mangoapp-size-window-to-output.patch
          ../patches/mangohud/mangoapp-resize-only-when-needed.patch
          # Fix vkCreateDevice segfault on queues created with flags https://github.com/flightlessmango/MangoHud/issues/2123
          (final.fetchpatch {
            name = "vulkan-use-get-device-queue2-for-flagged-queues.patch";
            url = "https://github.com/flightlessmango/MangoHud/commit/c5728a94dba8352111ac6236585f0c489ec66f1f.diff";
            hash = "sha256-E5hNemmphk3gNRiN9Zqmjo5fRbMGN5UF0Fw2jiaVo+o=";
          })
        ];
    });
  })

  (final: prev: {
    rpcs3 = prev.rpcs3.overrideAttrs (prevAttrs: {
      version = "0.0.44-unstable-2026-12-30";
      src = prevAttrs.src.override {
        tag = null;
        rev = "43cc2751487d3fe2c194e8ed94eb40f49ee8b5dc";
        hash = "sha256-ZLfEAKp8cGJMD6qO5Q6imnLoohmWJjAg7UT6zXCzJxc=";

        # TODO(Sirius902) Drop once nixpkgs' rpcs3 checks out 3rdparty/libchdr/libchdr.
        postCheckout =
          (prevAttrs.src.postCheckout or "")
          + ''
            git -C "$out/3rdparty" submodule update --init libchdr/libchdr
          '';
      };

      # TODO(Sirius902) Drop once nixpkgs' rpcs3 installs udev rules with -m644 instead of -D.
      postInstall =
        (prevAttrs.postInstall or "")
        + ''
          chmod 644 $out/etc/udev/rules.d/*.rules
        '';

      passthru =
        (prevAttrs.passthru or {})
        // {
          updateScript = final.nix-update-script {
            extraArgs = [
              "--version=branch"
              "--version-regex=v(\\d+\\.\\d+\\.\\d+.*)"
            ];
          };
        };
    });
  })

  (final: prev: {
    shadps4 = prev.shadps4.overrideAttrs (prevAttrs: {
      version = "0.22.5-unstable-2026-12-30";

      src = prevAttrs.src.override {
        tag = null;
        rev = "e8f519eebf630d31e5f76b05099d568cfce2ebc9";
        hash = "sha256-HwbYsZZklRW/fciQufIvh7IruwdhNMQwK7g1ILn8QDg=";

        postCheckout = ''
          cd "$out"

          git rev-parse --short=8 HEAD > $out/COMMIT
          date -u -d "@$(git log -1 --pretty=%ct)" "+%Y-%m-%dT%H:%M:%SZ" > $out/SOURCE_DATE_EPOCH

          git -C externals submodule update --init --depth 1 \
            ImGuiFileDialog \
            LibAtrac9 \
            aacdec/fdk-aac \
            abseil-cpp \
            cpp-httplib \
            discord-rpc \
            glslang \
            hwinfo \
            imgui \
            libressl \
            libusb \
            minimp3 \
            protobuf \
            sirit \
            spdlog \
            tracy \
            zarchive \
            zstd \
            zydis
          git -C externals/sirit submodule update --init --depth 1 externals/SPIRV-Headers
          git -C externals/zydis submodule update --init --depth 1 dependencies/zycore
        '';
      };

      buildInputs =
        (prevAttrs.buildInputs or [])
        ++ [
          final.openal-soft
        ];

      # TODO(Sirius902) Drop once nixpkgs' shadps4 carries -latomic or Clang + libstdc++
      # stop emitting __atomic_compare_exchange calls for under-aligned std::atomic<T>.
      env =
        (prevAttrs.env or {})
        // {
          NIX_LDFLAGS = final.lib.concatStringsSep " " (
            final.lib.toList (prevAttrs.env.NIX_LDFLAGS or []) ++ ["-latomic"]
          );
        };

      cmakeBuildType = "Release";
      dontStrip = false;
      separateDebugInfo = true;

      passthru =
        (prevAttrs.passthru or {})
        // {
          updateScript = final.nix-update-script {
            extraArgs = [
              "--version=branch"
              "--version-regex=v\\.(.*)"
            ];
          };
        };
    });

    shadps4-qtlauncher = prev.shadps4-qtlauncher.overrideAttrs (prevAttrs: {
      version = "0-unstable-2026-12-26";

      src = prevAttrs.src.override {
        tag = null;
        rev = "3bf20a1c80e8d8aa582479c2c0318ffc4abe5c91";
        hash = "sha256-4m+lpwEqjenSaJTX0bYVz+DDEv/F3VFFLQz+L1PYjVk=";

        postCheckout = ''
          cd "$out"

          git rev-parse --short=8 HEAD > $out/COMMIT
          date -u -d "@$(git log -1 --pretty=%ct)" "+%Y-%m-%dT%H:%M:%SZ" > $out/SOURCE_DATE_EPOCH

          git -C externals submodule update --init --depth 1 \
            json \
            spdlog \
            volk
        '';
      };

      buildInputs =
        (prevAttrs.buildInputs or [])
        ++ [
          final.openal-soft
        ];

      passthru =
        (prevAttrs.passthru or {})
        // {
          updateScript = final.nix-update-script {
            extraArgs = [
              "--version=branch"
              "--version-regex=(0-unstable-.*)"
            ];
          };
        };
    });
  })

  (_: prev: let
    withBackgroundGamepadInput = launcher:
      launcher.overrideAttrs (prevAttrs: {
        qtWrapperArgs =
          (prevAttrs.qtWrapperArgs or [])
          ++ ["--set-default" "SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS" "1"];
      });
  in {
    kytyps5-qtlauncher = withBackgroundGamepadInput prev.kytyps5-qtlauncher;
    kytyps5-qtlauncher_chenxiao = withBackgroundGamepadInput prev.kytyps5-qtlauncher_chenxiao;
  })

  (final: prev: {
    hlsdk-portable = prev.hlsdk-portable.overrideAttrs (prevAttrs: {
      patches =
        (prevAttrs.patches or [])
        ++ [
          (final.fetchpatch {
            name = "npc-door-panic.patch";
            url = "https://github.com/FWGS/hlsdk-portable/compare/6ba528f2a36622a45c453f832934ab3adaca7c1c...7284904a3fc93173e0d5a5d8e16a0bb2e7e32d49.diff";
            hash = "sha256-gMjqvBEMK7gItyE5wmCq/RjOMLdzItZSKQqQS9o1a6w=";
          })
          (final.fetchpatch {
            name = "add-speed-hud.patch";
            url = "https://github.com/FWGS/hlsdk-portable/compare/3ff784875a72b0b6f128a7b717e3949de64ce9f1...ea3ff3448769f57457284de973f07e086a5cf440.diff";
            hash = "sha256-r1YVZQM/oX2dNUDR9IS8A3vQiH7RnNXG50w6EOeuv3Q=";
          })
        ];

      postPatch =
        (prevAttrs.postPatch or "")
        + ''
          substituteInPlace pm_shared/pm_shared.c \
            --replace-fail "PM_PreventMegaBunnyJumping();" "(void)0;"
        '';
    });

    hlsdk-portable-opfor = prev.hlsdk-portable-opfor.overrideAttrs (prevAttrs: {
      # NOTE(Sirius902) The retail M249 doesn't require being on the ground.
      postPatch =
        (prevAttrs.postPatch or "")
        + ''
          substituteInPlace dlls/gearbox/m249.cpp \
            --replace-fail "if (m_pPlayer->pev->flags & FL_ONGROUND)" "if (1)"
        '';
    });
  })

  (final: prev: let
    sdks = [
      final.hlsdk-portable
      final.hlsdk-portable-opfor
      final.hlsdk-portable-bshift
      final.hlsdk-portable-theyhunger
    ];
  in {
    xash3d-fwgs = prev.xash3d-fwgs.override {inherit sdks;};
    xash-dedicated = prev.xash-dedicated.override {inherit sdks;};
  })

  (final: prev: {
    poptracker = prev.poptracker.overrideAttrs (prevAttrs: {
      version = "0.36.0";
      src = prevAttrs.src.override {
        hash = "sha256-1zLWY+/qQ8/YH/Ts6HqgyRuQWmW03S1ruxI3ZDtUBtY=";
      };

      passthru =
        (prevAttrs.passthru or {})
        // {
          updateScript = final.nix-update-script {};
        };
    });
  })

  (final: prev: {
    n64recomp = prev.n64recomp.overrideAttrs (prevAttrs: {
      version = "0-unstable-2026-11-03";
      src = prevAttrs.src.override {
        tag = null;
        rev = "598ce2080004a5672d604dceadbda436045307b7";
        hash = "sha256-5qSPT47WNCej4SW8MMLWG3tZfJZEPaNFjrxfEyQfkKo=";
      };

      passthru =
        (prevAttrs.passthru or {})
        // {
          updateScript = final.nix-update-script {
            extraArgs = [
              "--version=branch"
              "--version-regex=(0-unstable-.*)"
            ];
          };
        };
    });
  })

  (final: prev: {
    z64decompress = prev.z64decompress.overrideAttrs (prevAttrs: {
      version = "1.0.3-unstable-2023-12-21";
      src = prevAttrs.src.override {
        tag = null;
        rev = "e2b3707271994a2a1b3afc6c3997a7cf6b479765";
        hash = "sha256-PHiOeEB9njJPsl6ScdoDVwJXGqOdIIJCZRbIXSieBIY=";
      };

      passthru =
        (prevAttrs.passthru or {})
        // {
          updateScript = final.nix-update-script {
            extraArgs = [
              "--version=branch"
              "--version-regex=v(.*)"
            ];
          };
        };
    });
  })

  (final: prev: {
    zelda64recomp = prev.zelda64recomp.overrideAttrs (prevAttrs: {
      version = "1.2.2-unstable-2026-09-25";
      src = prevAttrs.src.override {
        tag = null;
        rev = "b65c482ed672258eb684ab94a4e8c8aa662615ee";
        hash = "sha256-LyeTLz0tWJeskv/TXrbD4dPNsego935eBR+o5i1N5C4=";
      };

      passthru =
        (prevAttrs.passthru or {})
        // {
          updateScript = final.nix-update-script {
            extraArgs = [
              "--version=branch"
              "--version-regex=v(.*)"
            ];
          };
        };
    });
  })

  (final: prev: {
    dolphin-emu = prev.dolphin-emu.overrideAttrs (prevAttrs: let
      mgba = final.fetchFromGitHub {
        owner = "mgba-emu";
        repo = "mgba";
        rev = "0b40863f64d0940f333fa1c638e75f86f8a26a33";
        hash = "sha256-ZyeLpAXFDGhuAd55hOZSEdaBEI3yuuJgUwgqVS7YkdA=";
      };
      watcher = final.fetchFromGitHub {
        owner = "e-dant";
        repo = "watcher";
        rev = "06f84a1314be18f5e697ebbf28c0fab2d17c9c39";
        hash = "sha256-KoBJdjzYsZiZ/75z1fORpMHTnkSkUnAbxmOWke0a5xE=";
      };
    in {
      version = "2609b-unstable-2026-12-30";

      src = prevAttrs.src.override {
        tag = null;
        rev = "0eda94a58a31f5733e89206bff0863405d308b62";
        hash = "sha256-vC4u8KJKAiy19lgLxiECDW2CEBP5l8P3f8HoKhncmoA=";

        leaveDotGit = false;
        postFetch = ''
          echo "$rev" > $out/COMMIT
        '';
      };

      postPatch =
        (prevAttrs.postPatch or "")
        + ''
          grep -qF 'GIT_TAG ${mgba.rev}' Externals/mGBA/CMakeLists.txt \
            || { echo "stale mGBA pin" >&2; exit 1; }
          grep -qF 'GIT_TAG ${watcher.rev}' Externals/watcher/CMakeLists.txt \
            || { echo "stale watcher pin" >&2; exit 1; }
        '';

      cmakeFlags =
        (prevAttrs.cmakeFlags or [])
        ++ [
          (final.lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_MGBA" "${mgba}")
          (final.lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_WATCHER" "${watcher}")
        ];

      # Allow Archipelago's dolphin-memory-engine to read Dolphin's memory
      # via process_vm_readv despite ptrace_scope=1.
      postFixup =
        (prevAttrs.postFixup or "")
        + final.lib.optionalString final.stdenv.hostPlatform.isLinux (let
          allowPtrace = final.runCommandCC "allow-ptrace" {} ''
            mkdir -p $out/lib
            $CC -shared -fPIC -Wall -Wextra -Werror \
              -DSELF_PATH="\"$out/lib/allow-ptrace.so\"" \
              -o $out/lib/allow-ptrace.so -x c - <<'CSRC'
            #include <stdlib.h>
            #include <string.h>
            #include <sys/prctl.h>

            __attribute__((constructor))
            static void allow_ptrace(void) {
              prctl(PR_SET_PTRACER, PR_SET_PTRACER_ANY, 0UL, 0UL, 0UL);
              const char *preload = getenv("LD_PRELOAD");
              if (preload == NULL)
                return;
              const char *self = SELF_PATH;
              size_t self_len = strlen(self);
              char *buf = malloc(strlen(preload) + 1);
              if (buf == NULL)
                return;
              char *out = buf;
              const char *p = preload;
              while (*p != '\0') {
                while (*p == ':' || *p == ' ' || *p == '\t')
                  ++p;
                if (*p == '\0')
                  break;
                const char *end = p;
                while (*end != '\0' && *end != ':' && *end != ' ' && *end != '\t')
                  ++end;
                size_t len = (size_t)(end - p);
                if (len != self_len || memcmp(p, self, self_len) != 0) {
                  if (out != buf)
                    *out++ = ':';
                  memcpy(out, p, len);
                  out += len;
                }
                p = end;
              }
              *out = '\0';
              if (out == buf)
                unsetenv("LD_PRELOAD");
              else
                setenv("LD_PRELOAD", buf, 1);
              free(buf);
            }
            CSRC
          '';
        in ''
          for exe in "$out/bin/dolphin-emu" "$out/bin/dolphin-emu-nogui"; do
            if [ -x "$exe" ]; then
              wrapProgram "$exe" --prefix LD_PRELOAD : "${allowPtrace}/lib/allow-ptrace.so"
            fi
          done
        '');

      passthru =
        (prevAttrs.passthru or {})
        // {
          updateScript = final.nix-update-script {
            extraArgs = [
              "--version=branch"
              "--version-regex=([0-9]+[a-z]+-unstable-.*)"
            ];
          };
        };
    });
  })

  (final: prev: {
    croc = prev.croc.overrideAttrs (finalAttrs: prevAttrs: {
      version = "11.7.5";

      src = prevAttrs.src.override {
        rev = null;
        tag = "v${finalAttrs.version}";
        hash = "sha256-IMt8qjvrwxpj7SUP4W5SavWVSO4qiYnOtBtSlWO3NCM=";
      };

      vendorHash = "sha256-Hbq9vJJp5jFlYMQdDiDvh64+szNiuwJ7qHlGh/YqtHU=";

      passthru =
        (prevAttrs.passthru or {})
        // {
          updateScript = final.nix-update-script {};
        };
    });
  })

  (final: prev: {
    # TODO(Sirius902) Drop once nixpkgs' steamcmd stops fetching solely from
    # web.archive.org, which began blocking fetchurl's curl User-Agent with HTTP 429.
    steamcmd = prev.steamcmd.overrideAttrs {
      src = final.fetchurl {
        urls = [
          "mirror://debian/pool/non-free/s/steamcmd/steamcmd_0~20180105.orig.tar.xz"
          "https://launchpad.net/ubuntu/+archive/primary/+files/steamcmd_0~20180105.orig.tar.xz"
        ];
        hash = "sha256-jOVOeqSNL9lkpUGl02rxMK+3Bwlge6pjVe2wFKpiTA0=";
      };

      # Debian's orig tarball has a single top-level directory and places
      # `steamcmd` at its root rather than under `linux32/`.
      preUnpack = "";
      postUnpack = ''
        mkdir -p "$sourceRoot/linux32"
        mv "$sourceRoot/steamcmd" "$sourceRoot/linux32/steamcmd"
      '';
    };
  })
]
