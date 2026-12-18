# Synergy dedicated server for a microVM guest (modules/nixos/microvms). Nothing
# updates it: downloading Synergy takes the owner's Steam login. `vm console`
# reaches its console, and all output goes to the journal.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.synergyds;
  console = import ../console.nix {inherit lib pkgs;};

  fifo = "/run/synergyds.stdin";
in {
  options.services.synergyds = {
    enable = lib.mkEnableOption "synergyds";

    port = lib.mkOption {
      type = lib.types.port;
      default = 27015;
      description = "Port number for the server to listen on.";
    };

    insecure = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether to disable VAC (Valve Anti-Cheat).";
    };

    maxplayers = lib.mkOption {
      type = lib.types.ints.positive;
      default = 8;
      description = "Maximum number of players allowed on the server.";
    };

    map = lib.mkOption {
      type = lib.types.str;
      default = "d1_trainstation_01";
      description = "Starting map for the server.";
    };

    dataDir = lib.mkOption {
      type = lib.types.path;
      default = config.my.vm.dataPath;
      defaultText = lib.literalExpression "config.my.vm.dataPath";
      description = ''
        The service user's home, holding the Steam install with Synergy.
      '';
    };

    extraCommandLine = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Extra command-line arguments to pass to srcds_linux, split on
        whitespace without shell quote parsing.
      '';
    };

    extraCommandLineFile = lib.mkOption {
      type = lib.types.nullOr (lib.types.pathWith {
        inStore = false;
        absolute = true;
      });
      default = null;
      description = ''
        File with extra command-line arguments to pass to srcds_linux (split on
        whitespace without shell quote parsing), read at service start so the
        contents stay out of the Nix store.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.synergyds = {
      description = "Synergy server service user";
      home = cfg.dataDir;
      isSystemUser = true;
      group = "synergyds";
    };

    users.groups.synergyds = {};

    systemd.sockets.synergyds = console.mkConsoleSocket {
      unit = "synergyds";
      inherit fifo;
      user = "synergyds";
    };

    systemd.services.synergyds = {
      description = "Synergy Dedicated Server";
      wantedBy = ["multi-user.target"];
      requires = ["synergyds.socket"];
      after = [
        "network.target"
        "synergyds.socket"
      ];
      unitConfig.RequiresMountsFor = [cfg.dataDir] ++ lib.optional (cfg.extraCommandLineFile != null) cfg.extraCommandLineFile;

      # srcds_linux requires an executable stack; glibc >= 2.39 disallows
      # this by default, so we must opt back in via GLIBC_TUNABLES.
      environment.GLIBC_TUNABLES = "glibc.rtld.execstack=2";

      serviceConfig = {
        User = "synergyds";
        Group = "synergyds";
        WorkingDirectory = cfg.dataDir;

        LoadCredential = lib.mkIf (cfg.extraCommandLineFile != null) [
          "extra-command-line:${cfg.extraCommandLineFile}"
        ];

        StandardInput = "socket";
        StandardOutput = "journal";
        StandardError = "journal";

        TasksMax = 128;
        LimitNOFILE = 4096;

        # srcds_linux looks for steamclient.so here first and otherwise loads an
        # older bundled copy; this points it at steamcmd's current one.
        ExecStartPre = pkgs.writeShellScript "synergyds-prestart" ''
          set -euo pipefail
          mkdir -p ${lib.escapeShellArg "${cfg.dataDir}/.steam/sdk32"}
          ln -sfn ${lib.escapeShellArg "${cfg.dataDir}/.local/share/Steam/linux32/steamclient.so"} ${lib.escapeShellArg "${cfg.dataDir}/.steam/sdk32/steamclient.so"}
        '';

        # NOTE(Sirius902) script(1) allocates a PTY so srcds_linux sees a real
        # terminal and uses stdin/stdout as normal.
        ExecStart = let
          # FUTURE(Sirius902) Force insecure when preloading stuff like this?
          srcdsScript = pkgs.writeShellScript "synergyds-srcds" ''
            extra_argv=()
            if [ -n "''${SRCDS_EXTRA_ARGS:-}" ]; then
              IFS=$' \t\n' read -r -d "" -a extra_argv <<< "$SRCDS_EXTRA_ARGS" || true
            fi
            unset SRCDS_EXTRA_ARGS
            exec env LD_PRELOAD=${lib.escapeShellArg "${cfg.dataDir}/libsynergy_abh.so"} LD_LIBRARY_PATH=".:bin:''${LD_LIBRARY_PATH:-}" ./srcds_linux \
              -console \
              -game synergy \
              -port ${toString cfg.port} \
              ${lib.optionalString cfg.insecure "-insecure"} \
              +maxplayers ${toString cfg.maxplayers} \
              +map ${lib.escapeShellArg cfg.map} \
              +log on \
              "''${extra_argv[@]}"
          '';
        in
          pkgs.writeShellScript "synergyds-start" ''
            set -euo pipefail
            cd ${lib.escapeShellArg "${cfg.dataDir}/.steam/root/Steamapps/common/Synergy"}
            export SRCDS_EXTRA_ARGS=${lib.escapeShellArg cfg.extraCommandLine}
            ${lib.optionalString (cfg.extraCommandLineFile != null) ''export SRCDS_EXTRA_ARGS="$SRCDS_EXTRA_ARGS''${SRCDS_EXTRA_ARGS:+ }$(<"$CREDENTIALS_DIRECTORY/extra-command-line")"''}
            exec ${lib.getExe pkgs.steam-run} env SHELL=/bin/bash ${lib.getExe' pkgs.util-linux "script"} -qfc ${srcdsScript} /dev/null
          '';

        ExecStop = console.mkFifoStop {
          name = "synergyds";
          inherit fifo;
          command = "quit";
        };

        Restart = "always";
        RestartSec = "10s";
        SuccessExitStatus = "0 130";
      };
    };

    my.vm = {
      dataUser = "synergyds";
      console = {
        unit = "synergyds.service";
        input = fifo;
      };
    };
  };
}
