final: _: let
  # Attach top-level package attributes outside `passthru` so outer wrappers
  # copying `pkg.passthru` do not inherit an inner `override`.
  forwardAttrs = wrap: pkg:
    final.lib.extendDerivation true (
      final.lib.optionalAttrs (pkg ? version) {inherit (pkg) version;}
      // final.lib.optionalAttrs (pkg ? pname) {inherit (pkg) pname;}
      // final.lib.optionalAttrs (pkg ? override && final.lib.isFunction pkg.override) {
        override = final.lib.mirrorFunctionArgs pkg.override (args: wrap (pkg.override args));
      }
      // final.lib.optionalAttrs (pkg ? overrideAttrs && final.lib.isFunction pkg.overrideAttrs) {
        overrideAttrs = f: wrap (pkg.overrideAttrs f);
      }
    );
in {
  # Re-export `pkg` with every `bin/` entry wrapped in a clean Nix driver and
  # loader environment for non-NixOS Steam launches (no `/run/opengl-driver`,
  # foreign Steam runtime env vars). See docs/steam-deck.md.
  wrapForSteam = pkg: let
    inherit (final.lib) concatLists escapeShellArgs mapAttrsToList;
    inherit (final) mesa;

    # mesa names each ICD manifest for the CPU family meson built it for.
    vulkanArch = final.stdenv.hostPlatform.parsed.cpu.name;

    # Static C entry point: ld.so evaluates Steam's LD_PRELOAD before a shell
    # wrapper starts, and an unresolved libGL.so.1 in a preloaded object aborts
    # the dynamic interpreter immediately.
    shim = final.writeText "wrap-for-steam.c" ''
      #include <stdio.h>
      #include <stdlib.h>
      #include <string.h>
      #include <unistd.h>

      int main(int argc, char **argv) {
        /* Hardlinked under every bin/ name: resolve /proc/self/exe to locate
           the sibling .<name>-env wrapper in the same store directory. */
        char self[4096];
        char target[4096];
        ssize_t len = readlink("/proc/self/exe", self, sizeof(self) - 1);
        if (len < 0) {
          perror("/proc/self/exe");
          return 127;
        }
        if ((size_t)len >= sizeof(self) - 1) {
          fprintf(stderr, "/proc/self/exe: path too long\n");
          return 127;
        }
        self[len] = '\0';

        char *slash = strrchr(self, '/');
        if (slash == NULL) {
          fprintf(stderr, "%s: not an absolute path\n", self);
          return 127;
        }
        *slash = '\0';
        int n = snprintf(target, sizeof(target), "%s/.%s-env", self, slash + 1);
        if (n < 0 || (size_t)n >= sizeof(target)) {
          fprintf(stderr, "%s: wrapper path too long\n", self);
          return 127;
        }

        unsetenv("LD_PRELOAD");
        unsetenv("LD_AUDIT");
        unsetenv("LD_LIBRARY_PATH");
        unsetenv("GCONV_PATH");
        unsetenv("LOCPATH");
        /* Preserves argv[0] across the shebang exec (multi-call binaries like
           `nix` dispatch on it). */
        if (argc > 0) {
          setenv("WRAP_FOR_STEAM_ARGV0", argv[0], 1);
        } else {
          unsetenv("WRAP_FOR_STEAM_ARGV0");
        }
        execv(target, argv);
        perror(target);
        return 127;
      }
    '';

    unset = [
      # Loader. Cleared once already by the shim, before this script's own
      # interpreter loaded; repeated here so the list stays one thing.
      "LD_PRELOAD"
      "LD_AUDIT"

      # pressure-vessel points these at its own SDL, which then replaces the
      # whole SDL ABI in-process.
      "SDL_DYNAMIC_API"
      "SDL3_DYNAMIC_API"

      # Private glibc module formats.
      "GCONV_PATH"
      "LOCPATH"

      # Driver discovery, superseded by the set below or wrong outright.
      "VK_ICD_FILENAMES"
      # Additive, so `VK_DRIVER_FILES` does not neutralise it.
      "VK_ADD_DRIVER_FILES"
      "VK_LAYER_PATH"
      "VK_ADD_LAYER_PATH"
      "VK_IMPLICIT_LAYER_PATH"
      "VK_ADD_IMPLICIT_LAYER_PATH"
      "VK_INSTANCE_LAYERS"
      "VK_LOADER_LAYERS_ENABLE"
      "VK_LOADER_DRIVERS_DISABLE"
      "VK_LOADER_DRIVERS_SELECT"
      "LIBGL_DRIVERS_PATH"
      "VDPAU_DRIVER_PATH"
      "GBM_BACKEND"
      "__EGL_VENDOR_LIBRARY_DIRS"

      # Toolkit plugin trees.
      "GTK_PATH"
      "GTK_IM_MODULE_FILE"
      "GDK_PIXBUF_MODULE_FILE"
      "GIO_MODULE_DIR"
      "GIO_EXTRA_MODULES"
      "GSETTINGS_SCHEMA_DIR"
      "GST_PLUGIN_PATH"
      "GST_PLUGIN_PATH_1_0"
      "GST_PLUGIN_SYSTEM_PATH"
      "GST_PLUGIN_SYSTEM_PATH_1_0"
      "QT_PLUGIN_PATH"
      "QT_QPA_PLATFORM_PLUGIN_PATH"
      "QML_IMPORT_PATH"
      "QML2_IMPORT_PATH"

      # Interpreters and audio.
      "PYTHONPATH"
      "PYTHONHOME"
      "PERL5LIB"
      "PERLLIB"
      "ALSA_CONFIG_PATH"
      "ALSA_PLUGIN_DIR"
    ];

    set = {
      # GLX loads its vendor by bare soname (no manifest), so it needs
      # LD_LIBRARY_PATH; the JSON manifests below already use store paths.
      LD_LIBRARY_PATH = "${mesa}/lib";
      __GLX_VENDOR_LIBRARY_NAME = "mesa";
      __EGL_VENDOR_LIBRARY_FILENAMES = "${mesa}/share/glvnd/egl_vendor.d/50_mesa.json";
      # Pin a single host ICD (AMD on Steam Deck) rather than the icd.d dir,
      # which also exposes lavapipe as a software Vulkan device.
      VK_DRIVER_FILES = "${mesa}/share/vulkan/icd.d/radeon_icd.${vulkanArch}.json";
      LIBVA_DRIVERS_PATH = "${mesa}/lib/dri";
      GBM_BACKENDS_PATH = "${mesa}/lib/gbm";
    };

    # buildFHSEnv replaces /usr, hiding host /usr/share/fonts and breaking
    # /etc/fonts/conf.d symlinks into /usr/share/fontconfig/conf.default.
    fontsConf = final.makeFontsConf {
      fontDirectories = [];
      includes = [
        "${final.fontconfig.out}/etc/fonts/conf.d"
        "/etc/fonts/conf.d"
      ];
    };

    # Steam sources no login profile, so nothing has set these.
    setDefault = {
      FONTCONFIG_FILE = "${fontsConf}";
      LOCALE_ARCHIVE = "${final.glibcLocalesUtf8}/lib/locale/locale-archive";
      SSL_CERT_FILE = "${final.cacert}/etc/ssl/certs/ca-bundle.crt";
    };

    args =
      [
        "--run"
        "wrapForSteamArgv0=\${WRAP_FOR_STEAM_ARGV0-$0}; unset WRAP_FOR_STEAM_ARGV0"
        "--argv0"
        "$wrapForSteamArgv0"
      ]
      ++ concatLists (
        map (name: ["--unset" name]) unset
        ++ mapAttrsToList (name: value: ["--set" name value]) set
        ++ mapAttrsToList (name: value: ["--set-default" name value]) setDefault
      );
  in
    # Preserve `pkg.name`: Home Manager retires previous profiles by matching
    # store paths ending in "home-manager-path", so adding a suffix causes
    # activation file conflicts.
    forwardAttrs final.wrapForSteam pkg (
      final.runCommandCC pkg.name {
        nativeBuildInputs = [final.makeWrapper];
        buildInputs = [final.glibc.static];
        preferLocalBuild = true;
        allowSubstitutes = false;
        passthru = (pkg.passthru or {}) // {unwrapped = pkg;};
        # An `outputsToInstall` naming outputs this derivation lacks breaks
        # every `buildEnv`; the rest of `meta` carries through, `priority`
        # included.
        meta = removeAttrs (pkg.meta or {}) ["outputsToInstall"];
      } ''
        shopt -s nullglob

        mkdir -p $out
        for entry in ${pkg}/*; do
          ln -s "$entry" "$out/$(basename "$entry")"
        done

        if [ -d ${pkg}/bin ]; then
          rm $out/bin
          mkdir $out/bin
          $CC -Os -static -o "$out/bin/.wrap-for-steam" ${shim}
          for exe in ${pkg}/bin/*; do
            name=$(basename "$exe")
            # Skip non-executable bin/ entries so makeWrapper does not abort on
            # the merged profile without naming the offending package.
            if [ ! -f "$exe" ] || [ ! -x "$exe" ]; then
              ln -s "$exe" "$out/bin/$name"
              continue
            fi
            makeWrapper "$exe" "$out/bin/.$name-env" ${escapeShellArgs args}
            ln "$out/bin/.wrap-for-steam" "$out/bin/$name"
          done
          rm "$out/bin/.wrap-for-steam"
        fi
      ''
    );

  # OpenGL has no implicit Vulkan-style layer, so preload libMangoHud_shim.so
  # gated on the same MANGOHUD/DISABLE_MANGOHUD vars the Vulkan layer checks.
  withMangoHud = pkg: let
    inherit (final) lib;
    libraryPath = lib.makeSearchPath "lib/mangohud" (
      [final.mangohud]
      ++ lib.optional (final.stdenv.hostPlatform.isx86_64 && final.stdenv.hostPlatform.isLinux) final.pkgsi686Linux.mangohud
    );
    gate = ''
      if [ "''${MANGOHUD-}" = 1 ] && [ -z "''${DISABLE_MANGOHUD+set}" ]; then
        case ":''${LD_LIBRARY_PATH-}:" in
          *:"${libraryPath}":*) ;;
          *) export LD_LIBRARY_PATH="${libraryPath}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ;;
        esac
        # A bare name, so ld.so picks the shim matching each process's ELF class.
        case ":''${LD_PRELOAD-}:" in
          *[:[:space:]]libMangoHud_shim.so[:[:space:]]*) ;;
          *) export LD_PRELOAD="''${LD_PRELOAD:+$LD_PRELOAD:}libMangoHud_shim.so" ;;
        esac
      fi
    '';
  in
    if !lib.meta.availableOn final.stdenv.hostPlatform final.mangohud
    then pkg
    else
      forwardAttrs final.withMangoHud pkg (
        final.runCommand pkg.name {
          nativeBuildInputs = [final.makeWrapper];
          preferLocalBuild = true;
          allowSubstitutes = false;
          passthru = (pkg.passthru or {}) // {unwrapped = pkg;};
          meta = removeAttrs (pkg.meta or {}) ["outputsToInstall"];
        } ''
          shopt -s nullglob

          mkdir -p $out
          for entry in ${pkg}/*; do
            ln -s "$entry" "$out/$(basename "$entry")"
          done

          if [ -d ${pkg}/bin ]; then
            rm $out/bin
            mkdir $out/bin
            for exe in ${pkg}/bin/*; do
              name=$(basename "$exe")
              if [ ! -f "$exe" ] || [ ! -x "$exe" ]; then
                ln -s "$exe" "$out/bin/$name"
                continue
              fi
              makeWrapper "$exe" "$out/bin/$name" --inherit-argv0 --run ${lib.escapeShellArg gate}
            done
          fi
        ''
      );
}
