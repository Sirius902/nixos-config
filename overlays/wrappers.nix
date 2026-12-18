final: _: {
  # `wrapForSteam pkg` re-exports a package with every `bin/` entry relaunched
  # through a fixed environment, so a Steam shortcut can point straight at it.
  # A launched process inherits the Steam runtime's loader, glibc-internal,
  # driver-discovery and toolkit-plugin variables, every one of them naming a
  # foreign closure; and a non-NixOS host has no `/run/opengl-driver`, the path
  # nixpkgs bakes into the GL and Vulkan dispatch libraries, leaving their
  # driver lookups nowhere to land. See docs/steam-deck.md.
  wrapForSteam = pkg: let
    inherit (final.lib) concatLists escapeShellArgs mapAttrsToList;
    inherit (final) mesa;

    # mesa names each ICD manifest for the CPU family meson built it for.
    vulkanArch = final.stdenv.hostPlatform.parsed.cpu.name;

    # `ld.so` acts on the loader variables before the first line of a wrapper
    # script can clear them, so the script's own interpreter is already a
    # casualty: Steam preloads an overlay that links `libGL.so.1`, a Nix
    # loader does not resolve it, and an unresolvable dependency of a
    # preloaded object is fatal rather than skipped. A static executable has
    # no interpreter for `ld.so` to act on, which is what makes this the only
    # thing that can safely be the entry point.
    shim = final.writeText "wrap-for-steam.c" ''
      #include <stdio.h>
      #include <stdlib.h>
      #include <string.h>
      #include <unistd.h>

      int main(int argc, char **argv) {
        /* One compiled shim is hardlinked to every name, so the wrapper to
           exec is derived rather than baked in. /proc/self/exe resolves the
           whole symlink chain from the profile, landing beside the wrapper
           in the same store directory. */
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
        /* The kernel overwrites argv[0] with the script path when it runs a
           shebang, so carrying it across takes a variable. A multi-call
           binary like `nix` dispatches on it. */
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
      # The GLX vendor is a bare soname `dlopen` with no manifest to name it
      # by, so a search path is the only mechanism left; both JSON manifests
      # below carry absolute store paths, which is why nothing else needs one.
      LD_LIBRARY_PATH = "${mesa}/lib";
      __GLX_VENDOR_LIBRARY_NAME = "mesa";
      __EGL_VENDOR_LIBRARY_FILENAMES = "${mesa}/share/glvnd/egl_vendor.d/50_mesa.json";
      # One ICD rather than the directory: a directory also enumerates
      # lavapipe, putting a software device into `vkEnumeratePhysicalDevices`.
      # `VK_DRIVER_FILES` replaces discovery rather than adding to it, so the
      # driver named here has to be the host's — AMD, for the Deck.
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
    # The name has to survive unchanged, with only the hash to tell the two
    # apart: home-manager retires the previous profile by selecting the store
    # path that `endswith "home-manager-path"`, so a suffix here leaves the
    # old one installed and every later activation dies on the file conflict.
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
          # A `bin/` entry that is not an executable file aborts makeWrapper,
          # and the error names the merged profile rather than the package it
          # came from.
          if [ ! -f "$exe" ] || [ ! -x "$exe" ]; then
            ln -s "$exe" "$out/bin/$name"
            continue
          fi
          makeWrapper "$exe" "$out/bin/.$name-env" ${escapeShellArgs args}
          ln "$out/bin/.wrap-for-steam" "$out/bin/$name"
        done
        rm "$out/bin/.wrap-for-steam"
      fi
    '';

  # OpenGL has no implicit layer for `MANGOHUD=1` to switch on, so the shim
  # has to be preloaded. Gating it on the variables the Vulkan layer's
  # manifest names, as the loader reads them, keeps a single switch for both
  # APIs.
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
      '';
}
