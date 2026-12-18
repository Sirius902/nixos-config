{
  lib,
  clangStdenv,
  fetchFromGitHub,
  fetchurl,
  linkFarm,
  cmake,
  ninja,
  pkg-config,
  python3,
  glslang,
  gitMinimal,
  llvmPackages,
  ffmpeg,
  libx11,
  sdl3,
  dejavu_fonts,
  versionCheckHook,
  nix-update-script,
}: let
  fetchContentSources = {
    opus = fetchFromGitHub {
      owner = "xiph";
      repo = "opus";
      rev = "ddbe48383984d56acd9e1ab6a090c54ca6b735a6";
      hash = "sha256-XUj2mV+5SVPGa6ZKTPa/eY5xVwkpPmCuGULxrVG0VOE=";
      # Opus derives its version from git metadata or a release tarball's package_version.
      postFetch = ''
        echo 'PACKAGE_VERSION="1.5.2"' > "$out/package_version"
      '';
    };
    openxr = fetchFromGitHub {
      owner = "KhronosGroup";
      repo = "OpenXR-SDK";
      rev = "f2448a8797c85814aa892efc1ab8707900fbcc78";
      hash = "sha256-glcHMArDabXbrxO4CY2QeTJFTeUTQH4v1O03LuhML7E=";
    };
    xbyak = fetchFromGitHub {
      owner = "herumi";
      repo = "xbyak";
      rev = "44a72f369268f7d552650891b296693e91db86bb";
      hash = "sha256-S4arAwbhTGsUhDFfy5fTGyDvCm0/x/LKiiPTAuRM8Yk=";
    };
    zydis = fetchFromGitHub {
      owner = "zyantific";
      repo = "zydis";
      rev = "120e0e705f8e3b507dc49377ac2879979f0d545c";
      fetchSubmodules = true;
      hash = "sha256-bjQCaYRA94CGBsxG+UOuDDyLrH3k2ERJbn0+7ITGLeU=";
    };
    zstd = fetchFromGitHub {
      owner = "facebook";
      repo = "zstd";
      rev = "f8745da6ff1ad1e7bab384bd1f9d742439278e99";
      hash = "sha256-tNFWIT9ydfozB8dWcmTMuZLCQmQudTFJIkSr0aG7S44=";
    };
    zarchive_source = fetchFromGitHub {
      owner = "Exzap";
      repo = "ZArchive";
      rev = "d2c717730092c7bf8cbb033b12fd4001b7c4d932";
      hash = "sha256-hX637O/mVLTzmG0a9swJu9w+3o26VHo+K/9RhMuf1lI=";
    };
  };

  notoSans = let
    fetchNotoSans = file: hash: {
      name = baseNameOf file;
      path = fetchurl {
        url = "https://raw.githubusercontent.com/notofonts/notofonts.github.io/42af67ccd12bc0e31ed85384bf73e39248265374/fonts/${file}";
        inherit hash;
      };
    };
  in
    linkFarm "noto-sans" [
      (fetchNotoSans "LICENSE" "sha256-8glbCL7QiyOm/iYRL81nmivuPwAu7wd+sF0hXtEFG9g=")
      (fetchNotoSans "NotoSans/hinted/ttf/NotoSans-Regular.ttf" "sha256-R4xVjqcWAzzWDANDj2KN+nVpTc9rX21QWi8F/StPOCM=")
      (fetchNotoSans "NotoSans/hinted/ttf/NotoSans-Bold.ttf" "sha256-HfB1o4D8fLiYrPZMH3s7TdeA3jyqhgF4v5Kd41gXqRM=")
      (fetchNotoSans "NotoSans/hinted/ttf/NotoSans-Italic.ttf" "sha256-Rn4/ie7KQQi7hxCiueDPIoGsVtWwYJIRqDd20FBe7LU=")
      (fetchNotoSans "NotoSans/hinted/ttf/NotoSans-BoldItalic.ttf" "sha256-G2AqnWNTvkLJHfCXpIV7afomlvJnA9ejO1ShXYfCYiw=")
    ];
in
  clangStdenv.mkDerivation (finalAttrs: {
    pname = "kytyps5";
    version = "0-unstable-2026-12-04";

    src = fetchFromGitHub {
      owner = "KytyPS5";
      repo = "KytyPS5";
      rev = "d3e325159e5ce6cdb580c6f6b360430489fd0cda";
      hash = "sha256-4CpxH4K/+U3tyr5XL0qJLSaokdYEGOwOzorFHKtHVII=";
      postCheckout = ''
        git -C "$out" log -1 --pretty=%ct > "$out/SOURCE_DATE_EPOCH"

        git -C "$out/3rdparty" submodule update --init --depth 1 \
          LibAtrac9 \
          SPIRV-Headers \
          SPIRV-Tools \
          Vulkan-Headers \
          VulkanMemoryAllocator \
          fmt \
          imgui \
          magic_enum \
          nlohmann_json \
          openal-soft \
          spdlog \
          tracy \
          xxHash
      '';
    };

    postPatch = ''
      check_pin() {
        local name="$1" url="$2" expected="$3" escaped_url actual
        escaped_url=$(printf '%s\n' "$url" | sed 's/[][\.^$*|]/\\&/g')
        actual=$(sed -n "\|GIT_REPOSITORY $escaped_url|{n;s/^[[:space:]]*GIT_TAG[[:space:]]*\([0-9a-f]\{40\}\).*/\1/p}" 3rdparty/CMakeLists.txt)
        if [[ "$actual" != "$expected" ]]; then
          echo "error: $name pin changed upstream: expected '$expected', got '$actual'" >&2
          echo "update $name in package.nix" >&2
          exit 1
        fi
      }
      ${lib.concatLines (lib.mapAttrsToList (name: src: "check_pin ${lib.escapeShellArgs [name src.gitRepoUrl src.rev]}") fetchContentSources)}

      # The ffmpeg-core submodule downloads a prebuilt static FFmpeg at configure time.
      install -Dm644 ${./ffmpeg.cmake} 3rdparty/ffmpeg-core/CMakeLists.txt
      # The SDL3 submodule builds statically and dlopens its backends by soname.
      install -Dm644 ${./sdl3.cmake} 3rdparty/SDL3/CMakeLists.txt
      # libFont's fallback font is downloaded at configure time unless each file already matches its hash.
      substituteInPlace 3rdparty/CMakeLists.txt \
        --replace-fail 'set(KYTY_NOTO_SANS_DIR "''${FETCHCONTENT_BASE_DIR}/noto-sans")' 'set(KYTY_NOTO_SANS_DIR "${notoSans}")'

      # A FETCHCONTENT_SOURCE_DIR override skips the declaration's PATCH_COMMAND.
      cp -r ${fetchContentSources.zarchive_source} zarchive-src
      chmod -R u+w zarchive-src
      git -C zarchive-src apply --ignore-whitespace ../3rdparty/patches/zarchive-reader.patch

      substituteInPlace src/generate_version.cmake \
        --replace-fail 'set(KYTY_GIT_VERSION "unknown")' 'set(KYTY_GIT_VERSION "${finalAttrs.version}")' \
        --replace-fail 'set(KYTY_GIT_HASH "unknown")' 'set(KYTY_GIT_HASH "${lib.substring 0 7 finalAttrs.src.rev}")' \
        --replace-fail 'set(KYTY_GIT_REVISION "unknown")' 'set(KYTY_GIT_REVISION "${finalAttrs.src.rev}")'

      # The version banner's date is __DATE__, which clang takes from SOURCE_DATE_EPOCH.
      export SOURCE_DATE_EPOCH="$(cat SOURCE_DATE_EPOCH)"

      substituteInPlace src/graphics/presentation/systemOverlay.cpp \
        --replace-fail /usr/share/fonts/truetype/dejavu/DejaVuSans.ttf ${dejavu_fonts}/share/fonts/truetype/DejaVuSans.ttf

      # Upstream strips Release links outright, which leaves separateDebugInfo nothing to separate.
      substituteInPlace CMakeLists.txt \
        --replace-fail '$<$<CONFIG:Release>:-Wl,--strip-all>' ""
    '';

    preConfigure = ''
      cmakeFlags+=("-DFETCHCONTENT_SOURCE_DIR_ZARCHIVE_SOURCE=$PWD/zarchive-src")
    '';

    nativeBuildInputs = [
      cmake
      ninja
      pkg-config
      python3
      glslang
      gitMinimal
      llvmPackages.bintools
    ];

    buildInputs = [
      ffmpeg
      # OpenXR-SDK's default xlib backend won't configure without X11.
      libx11
      sdl3
    ];

    cmakeFlags =
      [
        (lib.cmakeBool "KYTY_BUILD_LAUNCHER" false)
        (lib.cmakeBool "FETCHCONTENT_FULLY_DISCONNECTED" true)
      ]
      ++ lib.mapAttrsToList (name: src: lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_${lib.toUpper name}" "${src}") (removeAttrs fetchContentSources ["zarchive_source"]);

    # Opus's hardening checks embed __FILE__, which would keep its source tree in the closure.
    env.NIX_CFLAGS_COMPILE = "-fmacro-prefix-map=${fetchContentSources.opus}=opus";

    ninjaFlags = ["kyty_emulator"];

    strictDeps = true;
    __structuredAttrs = true;

    installPhase = ''
      runHook preInstall

      mkdir -p $out/bin $out/share/${finalAttrs.pname}
      cp -r kyty_emulator assets $out/share/${finalAttrs.pname}/
      ln -s ../share/${finalAttrs.pname}/kyty_emulator $out/bin/kyty_emulator

      install -Dm644 -t $out/share/licenses/${finalAttrs.pname} ../LICENSE ../LICENSES/Kyty-MIT.txt
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/opus ${fetchContentSources.opus}/COPYING
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/openxr ${fetchContentSources.openxr}/LICENSE
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/openal-soft ../3rdparty/openal-soft/{COPYING,BSD-3Clause,LICENSE-pffft}
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/noto-sans ${notoSans}/LICENSE

      runHook postInstall
    '';

    separateDebugInfo = true;
    stripDebugList = ["share/${finalAttrs.pname}"];

    nativeInstallCheckInputs = [versionCheckHook];
    versionCheckProgramArg = "--help";
    doInstallCheck = true;

    passthru.updateScript = nix-update-script {
      extraArgs = [
        "--version=branch"
        "--version-regex=(0-unstable-.*)"
      ];
    };

    meta = {
      description = "PlayStation 5 emulator";
      homepage = "https://github.com/KytyPS5/KytyPS5";
      license = with lib.licenses; [gpl2Only mit bsd2 bsd3 mit0 asl20 ofl lgpl2Plus];
      maintainers = with lib.maintainers; [sirius902];
      mainProgram = "kyty_emulator";
      platforms = ["x86_64-linux"];
    };
  })
