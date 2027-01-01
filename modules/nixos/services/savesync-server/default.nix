{
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  srv = config.my.savesyncServer;
  rep = config.my.savesyncReplica;
  repCfg = srv.replication;

  tomlFormat = pkgs.formats.toml {};

  serverConfigFile = tomlFormat.generate "savesync-server.toml" {
    data_dir = srv.dataDir;
    listen_addr =
      if lib.hasInfix ":" srv.listenAddress && !lib.hasPrefix "[" srv.listenAddress
      then "[${srv.listenAddress}]:${toString srv.port}"
      else "${srv.listenAddress}:${toString srv.port}";
    inherit (srv) port;
    allowed_host_labels = srv.allowedHostLabels;
    allowed_hosts = srv.allowedHosts;
    max_blob_bytes = srv.maxBlobBytes;
    min_free_bytes = srv.minFreeBytes;
    max_concurrent_requests = srv.maxConcurrentRequests;
    max_concurrent_uploads = srv.maxConcurrentUploads;
    max_games = srv.maxGames;
    max_conflicts_per_game_device = srv.maxConflictsPerGameDevice;
    lease_ttl_secs = srv.leaseTtlSecs;
    log_level = srv.logLevel;
    auth =
      {
        tailscale = {
          inherit (srv.auth.tailscale) enable;
          socket_path = srv.auth.tailscale.socketPath;
          allowed_users = srv.auth.tailscale.allowedUsers;
          allowed_nodes = srv.auth.tailscale.allowedNodes;
          allow_all_user_nodes = srv.auth.tailscale.allowAllUserNodes;
          allow_tagged = srv.auth.tailscale.allowTagged;
        };
      }
      // lib.optionalAttrs (srv.auth.tokensFile != null) {
        tokens_file = "/run/credentials/savesync-server.service/tokens";
      };
    retention = {
      keep_revisions = srv.retention.keepRevisions;
      keep_days = srv.retention.keepDays;
      keep_conflict_days = srv.retention.keepConflictDays;
      blob_grace_secs = srv.retention.blobGraceSecs;
    };
  };

  ensureDataDir = pkgs.writeShellApplication {
    name = "savesync-ensure-data-dir";
    runtimeInputs = [pkgs.coreutils];
    text = ''
      # ConditionPathIsMountPoint on the unit guards the mount point on the
      # host namespace before systemd sets up ReadWritePaths bind-mounts.
      data_dir=${lib.escapeShellArg srv.dataDir}
      if [ -L "$data_dir" ] || [ ! -d "$data_dir" ]; then
        echo "savesync: $data_dir must be an existing non-symlink directory" >&2
        exit 1
      fi
      chown -h savesync:savesync "$data_dir"
      chmod 0750 "$data_dir"
    '';
  };

  knownHostsFile = pkgs.writeText "savesync-replica-known-hosts" "${repCfg.targetHost} ${repCfg.targetHostKey}\n";

  backupScript = pkgs.writeShellApplication {
    name = "savesync-backup";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.netcat-openbsd
      pkgs.openssh
      pkgs.rsync
      pkgs.tailscale
      pkgs.util-linux
      srv.package
    ];
    text = ''
      data_dir=${lib.escapeShellArg srv.dataDir}
      target_host=${lib.escapeShellArg repCfg.targetHost}
      target_user=${lib.escapeShellArg repCfg.targetUser}

      if [ ! -f "$data_dir/db.sqlite" ]; then
        echo "savesync-backup: no db.sqlite yet; skipping"
        exit 0
      fi

      ts_json=$(tailscale status --json)
      backend_state=$(printf '%s' "$ts_json" | jq -r '.BackendState // ""')
      if [ "$backend_state" != "Running" ]; then
        echo "savesync-backup: local tailscaled is not Running ($backend_state)" >&2
        exit 1
      fi

      target_ip=$(printf '%s' "$ts_json" | jq -r --arg h "$target_host" '
        (.CurrentTailnet.MagicDNSSuffix // .MagicDNSSuffix // "" | ascii_downcase | gsub("^\\.+|\\.+$"; "")) as $sfx |
        [(.Peer // {})[]
          | select(.ShareeNode != true)
          | select(
              if $sfx != "" then
                ((.DNSName // "" | ascii_downcase | sub("\\.$"; "")) == (($h | ascii_downcase) + "." + $sfx))
              else
                ((.DNSName // "" | split(".")[0] | ascii_downcase) == ($h | ascii_downcase))
              end
            )
          | ((.TailscaleIPs // []) | map(select(contains(":") | not)) | first) // (.TailscaleIPs // [] | first)
        ] | first // ""
      ')
      if [ -z "$target_ip" ]; then
        echo "savesync-backup: unable to resolve Tailscale peer '$target_host'" >&2
        exit 1
      fi

      case "$target_ip" in
        *:*) rsync_host="[$target_ip]" ;;
        *) rsync_host="$target_ip" ;;
      esac

      if ! nc -z -w 5 "$target_ip" 22 >/dev/null 2>&1; then
        echo "savesync-backup: replication target $target_host ($target_ip) is unreachable (likely powered off); skipping"
        exit 0
      fi

      tmp=$(mktemp -d)
      cleanup() {
        rm -rf -- "$tmp"
      }
      trap cleanup EXIT

      install -m 0400 "$CREDENTIALS_DIRECTORY/replica_key" "$tmp/key"

      ssh_cmd="ssh -F /dev/null -i $tmp/key -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o HostKeyAlias=$target_host -o GlobalKnownHostsFile=/dev/null -o UserKnownHostsFile=${knownHostsFile} -o StrictHostKeyChecking=yes"

      run_rsync() {
        local rc=0
        rsync "$@" || rc=$?
        case "$rc" in
          0) return 0 ;;
          # Transient mid-transfer connection drop (e.g. target powered off mid-sync).
          10|12|30|35)
            echo "savesync-backup: warning: rsync interrupted by connection loss (exit $rc); target replica remains consistent"
            exit 0
            ;;
          *)
            echo "savesync-backup: rsync failed with exit code $rc" >&2
            exit "$rc"
            ;;
        esac
      }

      exec 9>>"$data_dir/.gc.lock"
      flock --shared 9

      # Step 1: atomic online DB snapshot while holding shared .gc.lock so GC
      # cannot delete any blobs referenced by the snapshot.
      savesync-server backup-db --config ${serverConfigFile} --dest "$tmp/db.sqlite"

      # Step 2: upload new immutable blobs first (no --partial so interrupted
      # transfers never leave truncated files at canonical CAS paths).
      if [ -d "$data_dir/blobs" ]; then
        run_rsync -rt --no-links --no-devices --no-specials --no-perms \
          --chmod=Du=rwx,Dg=,Do=,Fu=rw,Fg=,Fo= \
          --exclude='/.tmp/' --exclude='/.tmp' \
          -e "$ssh_cmd" \
          "$data_dir/blobs/" "$target_user@$rsync_host:blobs/"
      fi

      # Step 3: atomically replace db.sqlite and purge any stale WAL/SHM files.
      run_rsync -rt --no-links --no-devices --no-specials --no-perms \
        --chmod=Fu=rw,Fg=,Fo= \
        --include='/db.sqlite' --include='/db.sqlite-wal' --include='/db.sqlite-shm' \
        --exclude='*' --delete --delay-updates \
        -e "$ssh_cmd" \
        "$tmp/" "$target_user@$rsync_host:."

      # Step 4: prune GC'd blobs on the replica only after db.sqlite commits.
      if [ -d "$data_dir/blobs" ]; then
        run_rsync -rt --no-links --no-devices --no-specials --no-perms \
          --chmod=Du=rwx,Dg=,Do=,Fu=rw,Fg=,Fo= \
          --exclude='/.tmp/' --exclude='/.tmp' --delete \
          -e "$ssh_cmd" \
          "$data_dir/blobs/" "$target_user@$rsync_host:blobs/"
      fi

      echo "savesync-backup: replicated cleanly to $target_host"
    '';
  };

  sandbox = {
    User = "savesync";
    Group = "savesync";
    UMask = "0077";
    SyslogLevelPrefix = true;
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    CapabilityBoundingSet = [""];
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    ProtectProc = "invisible";
    ProcSubset = "pid";
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    SystemCallFilter = ["@system-service" "~@privileged" "~@resources"];
    SystemCallArchitectures = "native";
    InaccessiblePaths = ["/nix/var/nix" "-/run/dbus" "-/run/udev" "-/persist"];
    # Leading '-' lets ExecStartPre report a clear missing-dir error instead of 226/NAMESPACE.
    ReadWritePaths = ["-${srv.dataDir}"];
  };

  mountUnit =
    if srv.requireMountPoint != null
    then "${utils.escapeSystemdPath srv.requireMountPoint}.mount"
    else null;
in {
  options.my.savesyncServer = {
    enable = lib.mkEnableOption "savesync content-addressed HTTP sync server";

    package = lib.mkPackageOption pkgs "savesync-server" {};

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/media/data/srv/savesync";
      description = "Directory holding db.sqlite and content-addressed blobs.";
    };

    requireMountPoint = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = srv.dataDir;
      description = "Guard server, GC, and backup startup with ConditionPathIsMountPoint so an unmounted drive never writes to tmpfs /.";
    };

    hotplugMount = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Wire savesync-server to the systemd .mount unit (for removable/nofail storage) rather than multi-user.target.";
    };

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "::";
      description = "Bind IP address (dual-stack :: by default).";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8420;
      description = "TCP listening port.";
    };

    allowedHostLabels = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [config.networking.hostName];
      description = "Short host labels dynamically expanded with tailscaled's MagicDNSSuffix for Host-header DNS-rebinding defense.";
    };

    allowedHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "Explicit additional Host header values permitted by the server.";
    };

    openFirewallInterfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = ["tailscale0"];
      description = "Network interfaces on which the server TCP port is opened.";
    };

    maxBlobBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 512 * 1024 * 1024;
    };

    minFreeBytes = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 1024 * 1024 * 1024;
    };

    maxConcurrentRequests = lib.mkOption {
      type = lib.types.ints.positive;
      default = 64;
    };

    maxConcurrentUploads = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4;
    };

    maxGames = lib.mkOption {
      type = lib.types.ints.positive;
      default = 256;
    };

    maxConflictsPerGameDevice = lib.mkOption {
      type = lib.types.ints.positive;
      default = 50;
    };

    leaseTtlSecs = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
    };

    logLevel = lib.mkOption {
      type = lib.types.enum ["error" "warn" "info" "debug"];
      default = "info";
      description = "Structured journald log verbosity for savesync-server.";
    };

    auth = {
      tailscale = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Authenticate peers via local tailscaled Whois.";
        };

        socketPath = lib.mkOption {
          type = lib.types.str;
          default = "/run/tailscale/tailscaled.sock";
        };

        allowedUsers = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [];
          description = "Allowlisted Tailscale UserProfile.LoginName values.";
        };

        allowedNodes = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [];
          description = "Allowlisted control-plane ComputedName values (case-insensitive).";
        };

        allowAllUserNodes = lib.mkOption {
          type = lib.types.bool;
          default = false;
        };

        allowTagged = lib.mkOption {
          type = lib.types.bool;
          default = false;
        };
      };

      tokensFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional root-owned JSON/TOML file path mapping device names to SHA-256 hex token digests (loaded via LoadCredential; str so secrets are never copied into /nix/store).";
      };
    };

    retention = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
      };
      calendar = lib.mkOption {
        type = lib.types.str;
        default = "weekly";
      };
      keepRevisions = lib.mkOption {
        type = lib.types.ints.positive;
        default = 50;
      };
      keepDays = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 30;
      };
      keepConflictDays = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 90;
      };
      blobGraceSecs = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 3600;
      };
    };

    replication = {
      enable = lib.mkEnableOption "graceful periodic replication to a warm savesync replica host";

      calendar = lib.mkOption {
        type = lib.types.str;
        default = "daily";
      };

      targetHost = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Short Tailscale peer hostname of the replica target.";
      };

      targetHostKey = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Pinned SSH host public key for targetHost (e.g. 'ssh-ed25519 AAAA...').";
      };

      targetUser = lib.mkOption {
        type = lib.types.str;
        default = "savesync";
      };

      sshKeyFile = lib.mkOption {
        type = lib.types.str;
        default = "/persist/config/savesync/replica_ed25519";
        description = "Root-owned (0400) private SSH key passed exclusively to savesync-backup via LoadCredential.";
      };
    };
  };

  options.my.savesyncReplica = {
    enable = lib.mkEnableOption "confined write-only rrsync warm replica target for savesync";

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/media/data/srv/savesync";
      description = "Directory accepting replicated savesync data (must be owned by savesync:savesync).";
    };

    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "SSH public keys allowed to replicate into dataDir via confined rrsync.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = !(srv.enable && rep.enable);
          message = "my.savesyncServer and my.savesyncReplica are mutually exclusive on the same host.";
        }
        {
          assertion = !(srv.enable && srv.hotplugMount && srv.requireMountPoint == null);
          message = "my.savesyncServer.hotplugMount requires requireMountPoint to be set.";
        }
        {
          assertion = !(srv.enable && !srv.auth.tailscale.enable && srv.auth.tokensFile == null);
          message = "my.savesyncServer requires at least one auth method (auth.tailscale.enable or auth.tokensFile).";
        }
        {
          assertion = !(srv.enable && srv.allowedHosts == [] && srv.allowedHostLabels == []);
          message = "my.savesyncServer requires allowedHostLabels or allowedHosts to be non-empty.";
        }
        {
          assertion = !(srv.enable && srv.auth.tailscale.enable && srv.auth.tailscale.allowedUsers == []);
          message = "my.savesyncServer.auth.tailscale.allowedUsers must be non-empty when Tailscale auth is enabled.";
        }
        {
          assertion = !(srv.enable && srv.auth.tailscale.enable && srv.auth.tailscale.allowedNodes == [] && !srv.auth.tailscale.allowAllUserNodes);
          message = "my.savesyncServer.auth.tailscale.allowedNodes must be non-empty unless allowAllUserNodes = true.";
        }
        {
          assertion = !(srv.enable && repCfg.enable && (repCfg.targetHost == "" || builtins.match ".*[[:space:]].*" repCfg.targetHost != null));
          message = "my.savesyncServer.replication.targetHost must be a non-empty hostname without whitespace when replication is enabled.";
        }
        {
          assertion = !(srv.enable && repCfg.enable && repCfg.targetHostKey == "");
          message = "my.savesyncServer.replication.targetHostKey must be set when replication is enabled.";
        }
        {
          assertion = !(rep.enable && rep.authorizedKeys == []);
          message = "my.savesyncReplica.authorizedKeys must be non-empty when enabled.";
        }
      ];
    }

    (lib.mkIf (srv.enable || rep.enable) {
      users.groups.savesync = {};
      users.users.savesync = {
        isSystemUser = true;
        group = "savesync";
        home = "/var/empty";
        # OpenSSH runs ForceCommand via `$SHELL -c`; nologin would reject rrsync.
        shell = lib.mkIf rep.enable pkgs.bash;
        openssh.authorizedKeys.keys = lib.mkIf rep.enable rep.authorizedKeys;
      };
    })

    (lib.mkIf srv.enable {
      networking.firewall.interfaces = lib.genAttrs srv.openFirewallInterfaces (_: {
        allowedTCPPorts = [srv.port];
      });

      systemd.services.savesync-server = {
        description = "savesync content-addressed game save sync server";
        wantedBy =
          if srv.hotplugMount
          then [mountUnit]
          else ["multi-user.target"];
        bindsTo = lib.optional srv.hotplugMount mountUnit;
        after =
          ["network.target"]
          ++ lib.optional srv.hotplugMount mountUnit
          ++ lib.optional (!srv.hotplugMount && config.boot.zfs.enabled) "zfs-mount.service"
          ++ lib.optional srv.auth.tailscale.enable "tailscaled.service";
        wants = lib.optional srv.auth.tailscale.enable "tailscaled.service";
        unitConfig = lib.optionalAttrs (srv.requireMountPoint != null) {
          ConditionPathIsMountPoint = srv.requireMountPoint;
        };
        serviceConfig =
          sandbox
          // {
            ExecStartPre = "+${lib.getExe ensureDataDir}";
            ExecStart = "${lib.getExe srv.package} serve --config ${serverConfigFile}";
            Restart = "on-failure";
            RestartSec = 5;
            RestrictAddressFamilies =
              ["AF_INET" "AF_INET6"]
              ++ lib.optional srv.auth.tailscale.enable "AF_UNIX";
          }
          // lib.optionalAttrs (srv.auth.tokensFile != null) {
            LoadCredential = ["tokens:${srv.auth.tokensFile}"];
          };
      };

      systemd.services.savesync-server-gc = lib.mkIf srv.retention.enable {
        description = "savesync retention garbage collection";
        after = lib.optional srv.hotplugMount mountUnit;
        unitConfig = lib.optionalAttrs (srv.requireMountPoint != null) {
          ConditionPathIsMountPoint = srv.requireMountPoint;
        };
        serviceConfig =
          sandbox
          // {
            Type = "oneshot";
            PrivateNetwork = true;
            RestrictAddressFamilies = [];
            ExecStart = "${lib.getExe srv.package} gc --config ${serverConfigFile}";
            Nice = 19;
            IOSchedulingClass = "idle";
          };
      };

      systemd.timers.savesync-server-gc = lib.mkIf srv.retention.enable {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = srv.retention.calendar;
          RandomizedDelaySec = "1h";
          Persistent = true;
        };
      };

      systemd.services.savesync-backup = lib.mkIf repCfg.enable {
        description = "Replicate savesync store to ${repCfg.targetHost}";
        after = ["tailscaled.service"] ++ lib.optional srv.hotplugMount mountUnit;
        wants = ["tailscaled.service"];
        unitConfig = lib.optionalAttrs (srv.requireMountPoint != null) {
          ConditionPathIsMountPoint = srv.requireMountPoint;
        };
        serviceConfig =
          sandbox
          // {
            Type = "oneshot";
            RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
            LoadCredential = ["replica_key:${repCfg.sshKeyFile}"];
            ExecStart = lib.getExe backupScript;
            Nice = 19;
            IOSchedulingClass = "idle";
          };
      };

      systemd.timers.savesync-backup = lib.mkIf repCfg.enable {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = repCfg.calendar;
          RandomizedDelaySec = "30m";
          Persistent = true;
        };
      };
    })

    (lib.mkIf rep.enable {
      services.openssh.extraConfig = lib.mkAfter ''
        Match User savesync Address 100.64.0.0/10,fd7a:115c:a1e0::/48
          AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u
          AuthenticationMethods publickey
          DisableForwarding yes
          PermitTTY no
          PermitUserRC no
          ForceCommand ${lib.getExe pkgs.rrsync} -wo -munge ${lib.escapeShellArg rep.dataDir}
        Match User savesync Address *,!100.64.0.0/10,!fd7a:115c:a1e0::/48
          DenyUsers savesync
          AuthorizedKeysFile none
          DisableForwarding yes
          PermitTTY no
          PermitUserRC no
          ForceCommand ${pkgs.coreutils}/bin/false
        Match all
      '';
    })
  ];
}
