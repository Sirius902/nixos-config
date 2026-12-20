{
  lib,
  pkgs,
  ...
}: {
  imports = [
    ../../modules/home/games/base.nix
    ../../modules/home/helix.nix
    ../../modules/home/zellij

    # Wrap every profile bin/ entry so Steam's runtime cannot break nixpkgs
    # wrappers. Home Manager leaves home.path's `apply` unset.
    {options.home.path = lib.mkOption {apply = pkgs.wrapForSteam;};}
  ];

  home.username = "deck";
  home.homeDirectory = "/home/deck";
  home.stateVersion = "26.11";

  home.packages = [
    pkgs.croc
    pkgs.nh
    pkgs.nix
    pkgs.noto-fonts
    pkgs.noto-fonts-cjk-sans
    pkgs.noto-fonts-color-emoji
    pkgs.openmw
    pkgs.tes3mp
    (pkgs.discord-canary.override {withMoonlight = true;})
  ];

  # Prebuild fontconfig caches for Nix fonts so buildFHSEnv apps (Discord) find
  # fonts even though their FHS rootfs hides SteamOS's /usr/share/fonts.
  fonts.fontconfig.enable = true;

  programs.firefox = {
    enable = true;
    policies = {
      DisableTelemetry = true;
      DisableFirefoxStudies = true;
    };
  };

  # Bundle Nix inside the profile so activation does not rely on ambient PATH.
  nix.package = pkgs.nix;

  # SteamOS ships its own manpages and mime database, and nothing in a gamescope
  # session reads a Nix profile's copies.
  manual.manpages.enable = false;
  programs.man.enable = false;
  xdg.mime.enable = false;

  # Reuse the UTF-8 locale archive that wrapForSteam already references so the
  # generation does not carry a second uncached archive.
  i18n.glibcLocales = pkgs.glibcLocalesUtf8;
}
