{
  lib,
  stdenv,
  rustPlatform,
  fetchFromGitHub,
  copyDesktopItems,
  makeDesktopItem,
  autoPatchelfHook,
  libGL,
  libx11,
  libxcursor,
  libxcb,
  libxi,
  libxkbcommon,
  vulkan-loader,
  wayland,
  pkg-config,
  libudev-zero,
  nix-update-script,
}:
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "gcviewer";
  version = "0.1.0-unstable-2025-12-30";

  src = fetchFromGitHub {
    owner = "Sirius902";
    repo = "gcviewer";
    rev = "eb1b0e9ad499dbcc2cb90b4a2c133be689c8e2c6";
    hash = "sha256-U8cyKJ8bWGwFaDowLsI4yhvThvstOcaWkvk2KAIT12A=";
  };

  cargoBuildFlags = ["--no-default-features"];
  cargoHash = "sha256-ubrVF6WQg1brQoYJxY1sgNnWxwGr+FadO+C+EPJbeRU=";

  nativeBuildInputs = lib.optionals stdenv.hostPlatform.isLinux [
    copyDesktopItems
    pkg-config
    autoPatchelfHook
  ];

  runtimeDependencies = lib.optionals stdenv.hostPlatform.isLinux [
    # glibc unwinding and Mesa/Vulkan drivers dlopen libgcc_s.so.1 without a DT_NEEDED entry.
    stdenv.cc.cc.lib
    libxkbcommon
    vulkan-loader
    wayland
  ];

  buildInputs =
    lib.optionals stdenv.hostPlatform.isLinux [
      libGL
      libx11
      libxcursor
      libxcb
      libxi
      libudev-zero
    ]
    ++ finalAttrs.runtimeDependencies;

  __structuredAttrs = true;

  postInstall = lib.optionalString stdenv.hostPlatform.isLinux ''
    install -Dm644 resource/icon.png $out/share/pixmaps/gcviewer.png
  '';

  env.GCVIEWER_VERSION = "v${finalAttrs.version}";

  desktopItems = lib.optionals stdenv.hostPlatform.isLinux [
    (makeDesktopItem {
      name = "gcviewer";
      icon = "gcviewer";
      exec = "gcviewer";
      comment = finalAttrs.meta.description;
      desktopName = "gcviewer";
      categories = ["Utility"];
    })
  ];

  passthru.updateScript = nix-update-script {
    extraArgs = [
      "--version=branch=serial"
      "--version-regex=v(.*)"
    ];
  };

  meta = {
    description = "Customizable input viewer";
    homepage = "https://github.com/Sirius902/gcviewer";
    license = lib.licenses.asl20;
    maintainers = with lib.maintainers; [sirius902];
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
    mainProgram = "gcviewer";
  };
})
