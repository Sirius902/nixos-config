# Mitigations for the Intel I219-V (e1000e) "Detected Hardware Unit Hang", which wedges
# eno2, and with it the whole host, under a microVM's forwarded traffic. It's an unfixed
# NIC bug (github.com/lxc/incus-os/issues/849 among many), triggered specifically by
# KVM-guest virtio forwarding. Two layers: disable the offloads that trigger it, and a
# watchdog to self-recover since the fix isn't guaranteed and the host is remote. Retire
# this if the uplink moves to enp6s0 (a Realtek r8169 that doesn't have this bug).
{
  config,
  lib,
  pkgs,
  ...
}: let
  watchdog = pkgs.writeShellApplication {
    name = "eno2-hang-watchdog";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gawk
      pkgs.iproute2
      pkgs.iputils
      pkgs.util-linux
      config.systemd.package
    ];
    text = ''
      state=/run/eno2-hang-watchdog.fails
      stamp="''${STATE_DIRECTORY:-/var/lib/eno2-hang-watchdog}/last-reboot"
      carrier=$(cat /sys/class/net/eno2/carrier 2>/dev/null || true)
      gw=$(ip route show default dev eno2 2>/dev/null | awk '$1 == "default" && $2 == "via" {print $3; exit}' || true)
      prev_fails=$(cat "$state" 2>/dev/null || echo 0)
      [[ $prev_fails =~ ^[0-9]+$ ]] || prev_fails=0

      if [ "$carrier" != 1 ]; then
        rm -f "$state"
        exit 0
      fi

      if [ -z "$gw" ]; then
        # A link reset flushes the DHCP route; keep counting if the wedged NIC cannot re-acquire it.
        if [ "$prev_fails" -lt 3 ]; then
          rm -f "$state"
          exit 0
        fi
      elif ping -c1 -W2 "$gw" >/dev/null 2>&1; then
        rm -f "$state"
        exit 0
      fi

      fails=$((prev_fails + 1))
      echo "$fails" > "$state"
      logger -t eno2-hang-watchdog "gateway ''${gw:-<none>} unreachable, link up (#$fails)"

      if [ "$fails" = 3 ]; then
        logger -t eno2-hang-watchdog "resetting eno2"
        ip link set eno2 down
        sleep 3
        ip link set eno2 up
      elif [ "$fails" -ge 8 ]; then
        recent=$(journalctl -k -b --since "15 minutes ago" --no-pager 2>/dev/null || true)
        if grep -q "Detected Hardware Unit Hang" <<< "$recent"; then
          now=$(date +%s)
          last=$(cat "$stamp" 2>/dev/null || echo 0)
          [[ $last =~ ^[0-9]+$ ]] || last=0
          if [ $((now - last)) -gt 1800 ]; then
            printf '%s\n' "$now" > "$stamp.tmp"
            mv -f "$stamp.tmp" "$stamp"
            sync "$stamp"
            logger -t eno2-hang-watchdog "e1000e hang unrecovered by reset; rebooting"
            systemctl reboot
          fi
        fi
      fi
    '';
  };
in {
  environment.systemPackages = [pkgs.ethtool];

  # Re-applied on every eno2 up because NetworkManager can silently re-enable offloads.
  networking.networkmanager.dispatcherScripts = [
    {
      source = pkgs.writeShellScript "eno2-disable-offloads" ''
        if [ "$1" = eno2 ] && [ "$2" = up ]; then
          ${lib.getExe pkgs.ethtool} -K eno2 tso off gso off gro off tx-gso-partial off || true
        fi
      '';
    }
  ];

  # A hung TX engine looks like "gateway unreachable while the link is still up" — which
  # a cable/router outage doesn't (the link drops), so that signature gates recovery:
  # reset the NIC, and only reboot as a last resort (confirmed by the kernel's hang
  # message and rate-limited, so a genuinely dead NIC can't reboot-loop).
  systemd.services.eno2-hang-watchdog = {
    description = "Recover eno2 from an e1000e Hardware Unit Hang";
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "eno2-hang-watchdog";
      ExecStart = lib.getExe watchdog;
    };
  };
  systemd.timers.eno2-hang-watchdog = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitActiveSec = "60s";
    };
  };
}
