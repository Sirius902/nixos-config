{
  fetchFromGitHub,
  flac,
  lib,
  lua5_4_compat,
  makeShellWrapper,
  melonds,
  nix-update-script,
  stdenv,
}:
melonds.overrideAttrs (prevAttrs: {
  pname = "kh-melon-mix";
  version = "0.9.3-unstable-2026-12-22";

  src = fetchFromGitHub {
    owner = "vitor251093";
    repo = "KHMelonMix";
    rev = "1caf9fba2fcb2f9489b0a6a2b8d05754e2721bc7";
    hash = "sha256-l48TpvPOlyKfenASOazmyHESso1qT83la/IyuHJ1cq0=";
  };

  nativeBuildInputs =
    (prevAttrs.nativeBuildInputs or [])
    ++ [
      makeShellWrapper
    ];

  buildInputs =
    (prevAttrs.buildInputs or [])
    ++ [
      flac
      lua5_4_compat
    ];

  # wrapQtAppsHook uses makeBinaryWrapper, which does not support --run; wrap
  # once manually in postFixup with makeShellWrapper and qtWrapperArgs.
  dontWrapQtApps = true;

  # A bare melonDS collides with nixpkgs' melonds in a profile, so rename the
  # entry point on both platforms.
  postInstall =
    (prevAttrs.postInstall or "")
    + lib.optionalString stdenv.hostPlatform.isLinux ''
      mv $out/bin/melonDS $out/bin/MelonMix
    ''
    + lib.optionalString stdenv.hostPlatform.isDarwin ''
      mv $out/Applications/melonDS.app $out/Applications/MelonMix.app
      mv $out/Applications/MelonMix.app/Contents/MacOS/{melonDS,MelonMix}
      substituteInPlace $out/Applications/MelonMix.app/Contents/Info.plist \
        --replace-fail "<string>melonDS</string>" "<string>MelonMix</string>"
    '';

  # Run from a writable config dir while resolving any existing relative path
  # arguments against the caller's working directory first.
  # ScreenPanelGL::getWindowInfo passes QWidget::winId() as a wl_surface* on
  # Qt 6 Wayland, causing a fatal wl_display protocol error.
  postFixup =
    (prevAttrs.postFixup or "")
    + ''
      wrapProgramShell ${
        if stdenv.hostPlatform.isDarwin
        then "$out/Applications/MelonMix.app/Contents/MacOS/MelonMix"
        else "$out/bin/MelonMix"
      } \
        "''${qtWrapperArgs[@]}" \
        ${lib.optionalString stdenv.hostPlatform.isLinux "--set QT_QPA_PLATFORM xcb"} \
        --run '
          _resolved=()
          for _arg in "$@"; do
            if [[ "$_arg" != -* && "$_arg" != /* && -e "$_arg" ]]; then
              _resolved+=("$PWD/$_arg")
            else
              _resolved+=("$_arg")
            fi
          done
          set -- "''${_resolved[@]}"
          unset _resolved _arg
          CWD_DIR="''${XDG_CONFIG_HOME:-$HOME/.config}/kh-melon-mix"
          mkdir -p "$CWD_DIR"
          cd "$CWD_DIR"
        '
    ''
    + lib.optionalString stdenv.hostPlatform.isDarwin ''
      mkdir -p $out/bin
      ln -s $out/Applications/MelonMix.app/Contents/MacOS/MelonMix $out/bin/MelonMix
    '';

  passthru =
    (prevAttrs.passthru or {})
    // {
      updateScript = nix-update-script {
        extraArgs = [
          "--version=branch"
          "--version-regex=v(.*)"
        ];
      };
    };

  meta =
    (removeAttrs (prevAttrs.meta or {}) ["longDescription"])
    // {
      description = "Modified melonDS emulator for playing Kingdom Hearts DS games on PC";
      homepage = "https://github.com/vitor251093/KHMelonMix";
      mainProgram = "MelonMix";
      maintainers = with lib.maintainers; [sirius902];
    }
    // lib.optionalAttrs stdenv.hostPlatform.isDarwin {
      mainDarwinApp = "MelonMix.app";
    };
})
