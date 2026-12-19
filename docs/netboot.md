# Netboot recovery

A runbook for `raspberrypi`'s toggleable ProxyDHCP/TFTP/HTTP netboot server for
`hee-ho`: how the recovery image is staged, how normal boots fall through to
disk quickly, and how to rescue `hee-ho` over SSH when its local install won't
boot.

## How it works

`hee-ho`'s UEFI `BootOrder` puts `PXE IP4` (`eno2`) ahead of `Linux Boot
Manager` (`systemd-boot`), with `PXE IP6` after it. `raspberrypi` runs
`dnsmasq` on `enu1u4` in ProxyDHCP + TFTP mode (`port=0`, so `systemd-resolved`
is untouched) and ignores every MAC except `hee-ho`'s Ethernet interfaces:

- **Off (default, including after any Pi reboot):** `dnsmasq` serves x86_64
  `snp.efi` and `autoexec.ipxe` (`#!ipxe\nexit 1`) over TFTP. iPXE loads
  `autoexec.ipxe` via UEFI's cached DHCP/PXE state without a second DHCP and
  returns an `EFI_ERROR` status so the UEFI Boot Manager advances straight to
  `systemd-boot` (~2–3s instead of the ~60s PXE timeout). `netboot-http.service`
  does not run while disarmed.
- **On / oneshot:** `netboot-http.service` serves the staged `hosts/netboot`
  tree (`netboot.ipxe`, `bzImage`, `initrd`) over HTTP on port `8069`, and
  `autoexec.ipxe` chainloads `http://${proxydhcp/next-server}:8069/netboot.ipxe`.
  In `oneshot` mode, `netboot-http.service` atomically switches `autoexec.ipxe`
  back to `exit 1` and exits once `initrd` finishes streaming.
- **Pi offline:** `hee-ho` falls back to its original 60s PXE timeout and boots
  local disk.

## Staging the recovery image

Build and push `hosts/netboot` from an **`x86_64-linux`** host (or a host with
an `x86_64-linux` remote builder — `hosts/netboot` is `x86_64-linux`):

```console
$ just deploy-netboot
```

`PI_HOST` overrides the SSH target (`raspberrypi` by default). The recipe
streams `bzImage`, `initrd`, `netboot.ipxe`, and `revision` into a new release
directory under `/var/lib/netboot/`, atomically flips `/var/lib/netboot/image`,
and prunes older releases. Keep ~1.2 GiB free on `raspberrypi`'s `/var` so both
the old and new releases (~560 MiB each) fit during the swap.

## Booting `hee-ho` into recovery

On `raspberrypi`:

```console
$ netboot-recovery status
$ doas netboot-recovery oneshot
```

Use `doas netboot-recovery on` instead if you want `hee-ho` to keep booting
recovery across multiple reboots until you run `doas netboot-recovery off`.

Watch progress while `hee-ho` reboots (via SSH `doas reboot` or a power cycle):

```console
$ journalctl -u dnsmasq -u netboot-http -f
```

Once `initrd` finishes transferring in `oneshot` mode, `netboot-recovery status`
shows `mode: off` and `last recovery boot: <timestamp> <ip>`.

## Connecting and mounting `zroot`

`hosts/netboot` runs OpenSSH with your authorized keys on user `nixos`
(passwordless `sudo`) and the same Linux 7.3 + ZFS stack as `hee-ho`. Because
every netboot generates fresh SSH host keys, bypass `known_hosts` and jump
through `raspberrypi`:

```console
$ ssh -J raspberrypi -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null nixos@<ip>
```

If Linux NetworkManager gets a different DHCP lease than iPXE did (different
DHCP Client-ID), find `hee-ho`'s current LAN IP from `raspberrypi` with:

```console
$ ip neigh show dev enu1u4 | grep -i 04:d9:f5:1e:d3:71
```

Inside the recovery shell, inspect or mount `hee-ho`'s pools:

```console
$ sudo zpool import -f -R /mnt zroot
$ sudo mount /dev/disk/by-uuid/B6E4-F891 /mnt/boot
```

When finished, export the pool and `sudo reboot`. In `oneshot` mode (or after
`doas netboot-recovery off`), `hee-ho` boots straight back into local disk.

## Troubleshooting and escape hatches

- **Immediate bypass:** If `hee-ho` ever hangs or loops during normal PXE
  fallthrough, run `doas systemctl stop dnsmasq` on `raspberrypi` and
  power-cycle `hee-ho` to restore the original 60s timeout → local disk path.
- **Firmware quirks:** `my.netbootServer` exposes two knobs in
  `hosts/raspberrypi/configuration.nix`:
  - `localExitCode = "0"` if firmware wants `EFI_SUCCESS` instead of `exit 1`.
  - `ipxeBinary = "ipxe.efi"` to use iPXE's native NIC drivers instead of
    UEFI's SNP (`snp.efi`).
  - `debug = true` to temporarily turn on `dnsmasq`'s `log-dhcp` (off by
    default to avoid logging every LAN device's DHCP broadcasts to the SD card).
- **Moving `hee-ho`'s uplink off `eno2`:** `enp6s0` and `enp7s0` are already in
  `clientMacs`, but `netboot-minimal.nix` disables redistributable firmware.
  Intel `e1000e` (`eno2`) needs none; if the uplink moves to a Realtek `r8169`
  NIC that requires `rtl_nic/*` blobs, re-enable
  `hardware.enableRedistributableFirmware` in `hosts/netboot/configuration.nix`.
- **Moving `raspberrypi`'s USB dongle:** `enu1u4` is a USB-port-topology name;
  if the adapter moves to another USB port, update `my.netbootServer.interface`.
