{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.netbootServer;

  # aarch64 pkgs.ipxe builds arm64-efi and pkgsCross.gnu64 fails on x86-only
  # syslinux; extract only the UEFI binary from stock x86_64-linux ipxe so
  # cache.nixos.org supplies the input without retaining x86_64 syslinux in the
  # Pi's runtime closure.
  ipxeBinaryFile = pkgs.runCommandLocal cfg.ipxeBinary {} ''
    install -Dm644 ${inputs.nixpkgs.legacyPackages.x86_64-linux.ipxe}/${cfg.ipxeBinary} $out
  '';

  otherIpxeBinary =
    if cfg.ipxeBinary == "snp.efi"
    then "ipxe.efi"
    else "snp.efi";

  autoexecLocal = pkgs.writeText "autoexec-local.ipxe" ''
    #!ipxe
    exit ${cfg.localExitCode}
  '';

  # Try UEFI's cached DHCP/ProxyDHCP state before running dhcp: snp.efi binds
  # every NIC and bare dhcp stalls 15s per unplugged port and clears cached
  # proxydhcp settings.
  autoexecRecovery = pkgs.writeText "autoexec-recovery.ipxe" ''
    #!ipxe
    isset ''${proxydhcp/next-server} && set srv ''${proxydhcp/next-server} && goto have_srv ||
    isset ''${pxebs/next-server} && set srv ''${pxebs/next-server} && goto have_srv ||
    isset ''${proxydhcp/dhcp-server} && set srv ''${proxydhcp/dhcp-server} && goto have_srv ||
    :have_srv
    isset ''${ip} && isset ''${srv} && chain http://''${srv}:${toString cfg.httpPort}/netboot.ipxe ||
    dhcp || exit ${cfg.localExitCode}
    isset ''${proxydhcp/next-server} && set srv ''${proxydhcp/next-server} && goto boot ||
    isset ''${proxydhcp/dhcp-server} && set srv ''${proxydhcp/dhcp-server} && goto boot ||
    isset ''${srv} && goto boot ||
    set srv ''${next-server}
    :boot
    isset ''${srv} && chain http://''${srv}:${toString cfg.httpPort}/netboot.ipxe || exit ${cfg.localExitCode}
  '';

  netbootRecovery = pkgs.writeShellApplication {
    name = "netboot-recovery";
    runtimeInputs = [
      config.systemd.package
      pkgs.coreutils
    ];
    text =
      builtins.replaceStrings
      [
        "@stateDir@"
        "@autoexecLocal@"
        "@autoexecRecovery@"
        "@netbootUser@"
      ]
      [
        cfg.stateDir
        "${autoexecLocal}"
        "${autoexecRecovery}"
        "netboot"
      ]
      (builtins.readFile ./netboot-recovery.sh);
  };
in {
  options.my.netbootServer = {
    enable = lib.mkEnableOption "toggleable ProxyDHCP/TFTP/HTTP netboot recovery server";

    interface = lib.mkOption {
      type = lib.types.str;
      example = "enu1u4";
      description = "LAN interface to bind dnsmasq and open ProxyDHCP/TFTP/HTTP ports on.";
    };

    subnet = lib.mkOption {
      type = lib.types.str;
      example = "192.168.1.0";
      description = "LAN IPv4 network address for dnsmasq ProxyDHCP mode.";
    };

    clientMacs = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.str;
      example = ["04:d9:f5:1e:d3:71"];
      description = "Client MAC addresses served by ProxyDHCP; all other LAN clients are ignored.";
    };

    httpPort = lib.mkOption {
      type = lib.types.port;
      default = 8069;
      description = "TCP port for on-demand HTTP delivery of the staged netboot image.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/netboot";
      description = "Persistent directory holding staged recovery image releases and the active image symlink.";
    };

    deployUser = lib.mkOption {
      type = lib.types.str;
      default = "chris";
      description = "Local user owning stateDir so deploy-netboot can stage releases without root.";
    };

    ipxeBinary = lib.mkOption {
      type = lib.types.enum ["snp.efi" "ipxe.efi"];
      default = "snp.efi";
      description = "x86_64 UEFI iPXE binary served over TFTP.";
    };

    localExitCode = lib.mkOption {
      type = lib.types.enum ["1" "0"];
      default = "1";
      description = "Exit code passed to iPXE's exit command to advance UEFI BootOrder to local disk.";
    };

    debug = lib.mkEnableOption "verbose DHCP packet logging in dnsmasq";
  };

  config = lib.mkIf cfg.enable {
    users.users.netboot = {
      isSystemUser = true;
      group = "netboot";
      description = "Netboot recovery HTTP server";
    };
    users.groups.netboot = {};

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0755 ${cfg.deployUser} root -"
    ];

    services.dnsmasq = {
      enable = true;
      resolveLocalQueries = false;
      alwaysKeepRunning = true;
      settings = {
        port = 0;
        inherit (cfg) interface;
        bind-dynamic = true;
        enable-tftp = cfg.interface;
        tftp-root = "/run/netboot/tftp";
        log-dhcp = cfg.debug;
        dhcp-range = "${cfg.subnet},proxy";
        dhcp-host = map (mac: "${mac},set:netboot-client") cfg.clientMacs;
        dhcp-ignore = "tag:!netboot-client";
        pxe-service = [
          ''tag:netboot-client,x86-64_EFI,"Netboot",${cfg.ipxeBinary}''
          ''tag:netboot-client,BC_EFI,"Netboot",${cfg.ipxeBinary}''
        ];
      };
    };

    networking.firewall.interfaces.${cfg.interface} = {
      allowedUDPPorts = [67 69 4011];
      allowedTCPPorts = [cfg.httpPort];
    };

    systemd.services.netboot-init = {
      description = "Initialize runtime TFTP tree for netboot recovery";
      before = ["dnsmasq.service"];
      requiredBy = ["dnsmasq.service"];
      path = [pkgs.coreutils];
      restartTriggers = [ipxeBinaryFile autoexecLocal autoexecRecovery cfg.ipxeBinary];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        install -d -m 0755 -o netboot -g netboot /run/netboot /run/netboot/tftp

        ln -sfn ${ipxeBinaryFile} /run/netboot/tftp/.${cfg.ipxeBinary}.init
        chown -h netboot:netboot /run/netboot/tftp/.${cfg.ipxeBinary}.init
        mv -Tf /run/netboot/tftp/.${cfg.ipxeBinary}.init /run/netboot/tftp/${cfg.ipxeBinary}
        rm -f /run/netboot/tftp/${otherIpxeBinary}

        mode=off
        if [ -r /run/netboot/mode ]; then
          mode=$(tr -d '[:space:]' < /run/netboot/mode)
        fi
        case "$mode" in
          on|oneshot)
            target=${autoexecRecovery}
            ;;
          *)
            mode=off
            target=${autoexecLocal}
            ;;
        esac

        printf '%s\n' "$mode" > /run/netboot/.mode.init
        chmod 0644 /run/netboot/.mode.init
        chown netboot:netboot /run/netboot/.mode.init
        mv -f /run/netboot/.mode.init /run/netboot/mode

        ln -sfn "$target" /run/netboot/tftp/.autoexec.ipxe.init
        chown -h netboot:netboot /run/netboot/tftp/.autoexec.ipxe.init
        mv -Tf /run/netboot/tftp/.autoexec.ipxe.init /run/netboot/tftp/autoexec.ipxe
      '';
    };

    systemd.services.dnsmasq = {
      after = ["netboot-init.service"];
      requires = ["netboot-init.service"];
      serviceConfig.OOMScoreAdjust = -900;
    };

    systemd.services.netboot-http = {
      description = "On-demand HTTP server for NixOS netboot recovery image";
      after = ["network.target" "netboot-init.service"];
      requires = ["netboot-init.service"];
      serviceConfig = {
        Type = "notify";
        User = "netboot";
        Group = "netboot";
        UMask = "0022";
        Restart = "on-failure";
        OOMScoreAdjust = -900;
        ExecStart = lib.concatStringsSep " " [
          (lib.getExe pkgs.python3)
          "${./netboot-http.py}"
          "--port"
          (toString cfg.httpPort)
          "--image-dir"
          (lib.escapeShellArg "${cfg.stateDir}/image")
          "--run-dir"
          "/run/netboot"
          "--local-script"
          "${autoexecLocal}"
        ];
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectControlGroups = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        CapabilityBoundingSet = [""];
        RestrictAddressFamilies = ["AF_INET" "AF_UNIX"];
        ReadOnlyPaths = [cfg.stateDir];
        ReadWritePaths = ["/run/netboot"];
      };
    };

    environment.systemPackages = [netbootRecovery];
  };
}
