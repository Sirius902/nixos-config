{
  config,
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

  # protontricks expects x86_64 Proton and SteamLinuxRuntime_sniper paths.
  programs.steam.protontricks.enable = lib.mkIf config.programs.steam.enable (lib.mkOverride 900 false);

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
  nixpkgs.overlays = lib.mkAfter [
    (final: prev: let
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
    in {
      steam = wrapSteam prev.steam;
    })
  ];

  environment.systemPackages = [pkgs.fex];

  users.users.chris.extraGroups = [
    "accel"
    "sep-key"
  ];
}
