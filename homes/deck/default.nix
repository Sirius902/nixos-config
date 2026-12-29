{
  config,
  pkgs,
  ...
}: {
  imports = [
    ../../modules/home/games/base.nix
    ../../modules/home/games/x86.nix
    ../../modules/home/helix.nix
    ../../modules/home/savesync
    ../../modules/home/savesync/games.nix
    ../../modules/home/tailscale-user.nix
    ../../modules/home/zellij
  ];

  home.username = "deck";
  home.homeDirectory = "/home/deck";
  home.stateVersion = "26.11";

  # Talk to SteamOS's host systemd --user during Home Manager activation rather
  # than a newer nixpkgs systemctl whose D-Bus expectations may diverge.
  systemd.user.systemctlPath = "/usr/bin/systemctl";

  my.games = {
    wrappers = [pkgs.wrapForSteam];
    packages = [
      pkgs.openmw
      pkgs.tes3mp
    ];
  };
  my.tailscaleUser.enable = true;
  my.savesync = {
    enable = true;
    package = pkgs.savesync.override {
      zenity = pkgs.wrapForSteam pkgs.zenity;
    };
    proxy = "socks5h://${config.my.tailscaleUser.socks5Addr}";
  };

  home.packages = [
    pkgs.croc
    pkgs.glow
    pkgs.nh
    pkgs.nix
    pkgs.noto-fonts
    pkgs.noto-fonts-cjk-sans
    pkgs.noto-fonts-color-emoji
    (pkgs.wrapForSteam (pkgs.discord-canary.override {withMoonlight = true;}))
  ];

  programs.firefox = {
    enable = true;
    package = pkgs.wrapForSteam pkgs.firefox;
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
