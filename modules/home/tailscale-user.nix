{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.tailscaleUser;

  # Single derivation wrapping only `tailscale` (pointing it at the user-mode
  # socket) while re-exporting `tailscaled` unwrapped to avoid buildEnv clashes.
  tailscaleCli = pkgs.writeShellScript "tailscale-user-cli" ''
    set -eu
    sock="''${XDG_RUNTIME_DIR:-/run/user/$(${lib.getExe' pkgs.coreutils "id"} -u)}/tailscale/tailscaled.sock"
    exec ${lib.getExe' cfg.package "tailscale"} --socket="$sock" "$@"
  '';

  tailscaleWrapped = pkgs.runCommandLocal "tailscale-user" {} ''
    mkdir -p $out/bin
    ln -s ${tailscaleCli} $out/bin/tailscale
    ln -s ${lib.getExe' cfg.package "tailscaled"} $out/bin/tailscaled
  '';
in {
  options.my.tailscaleUser = {
    enable = lib.mkEnableOption "rootless user-mode Tailscale daemon via systemd --user";

    package = lib.mkPackageOption pkgs "tailscale" {};

    socks5Addr = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1:1055";
      description = "Local address for tailscaled's userspace SOCKS5 proxy.";
    };

    httpProxyAddr = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional local address for tailscaled's outbound HTTP proxy (disabled by default).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = pkgs.stdenv.hostPlatform.isLinux;
        message = "my.tailscaleUser requires Linux systemd --user.";
      }
    ];

    home.packages = [tailscaleWrapped];

    systemd.user.services.tailscaled = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
      Unit = {
        Description = "Tailscale node agent (rootless userspace networking)";
        X-SwitchMethod = "restart";
      };

      Service = {
        Type = "notify";
        Environment = [
          "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
        ];
        RuntimeDirectory = "tailscale";
        RuntimeDirectoryMode = "0700";
        StateDirectory = "tailscale";
        StateDirectoryMode = "0700";
        ExecStart = lib.concatStringsSep " " (
          [
            (lib.getExe' cfg.package "tailscaled")
            "--tun=userspace-networking"
            "--state=%S/tailscale/tailscaled.state"
            "--socket=%t/tailscale/tailscaled.sock"
            "--socks5-server=${cfg.socks5Addr}"
          ]
          ++ lib.optional (cfg.httpProxyAddr != null) "--outbound-http-proxy-listen=${cfg.httpProxyAddr}"
        );
        Restart = "on-failure";
        RestartSec = 5;
      };

      Install = {
        WantedBy = ["default.target"];
      };
    };
  };
}
