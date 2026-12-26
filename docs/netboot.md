# Netboot recovery

Staging the recovery image, toggling `raspberrypi`'s ProxyDHCP/TFTP/HTTP
netboot server, and rescuing `hee-ho` over SSH when local disk fails to boot.

## Boot flow

`hee-ho`'s UEFI `BootOrder` places `PXE IP4` (`eno2`) before `systemd-boot`.
`raspberrypi` runs `dnsmasq` on `enu1u4` in ProxyDHCP + TFTP mode (`port=0`,
leaving `systemd-resolved` untouched) and responds only to `hee-ho`'s Ethernet
MACs:

- **Off (default, including after Pi reboots):** serves `snp.efi` and
  `autoexec.ipxe` (`#!ipxe\nexit 1`) over TFTP. iPXE exits immediately using
  cached UEFI PXE state (~2-3s fallthrough to `systemd-boot` instead of the 60s
  PXE timeout). `netboot-http.service` stays stopped.
- **On / oneshot:** `netboot-http.service` serves `hosts/netboot`
  (`netboot.ipxe`, `bzImage`, `initrd`) over HTTP on port `8069`, and
  `autoexec.ipxe` chainloads it. In `oneshot` mode, the server atomically resets
  `autoexec.ipxe` to `exit 1` and exits once `initrd` finishes streaming.
- **Pi offline:** `hee-ho` hits the 60s PXE timeout and boots local disk.

## Staging the recovery image

Build and push `hosts/netboot` (`x86_64-linux`) from an `x86_64-linux` host (or
one with an `x86_64-linux` remote builder):

```console
$ just deploy-netboot
```

Override the SSH target with `PI_HOST` (default: `raspberrypi`). Deployment
streams `bzImage`, `initrd`, `netboot.ipxe`, and `revision` into
`/var/lib/netboot/`, atomically swaps `/var/lib/netboot/image`, and prunes old
releases. Keep ~1.2 GiB free on `raspberrypi`'s `/var` (~560 MiB per release).

## Booting `hee-ho` into recovery

On `raspberrypi`:

```console
$ netboot-recovery status
$ doas netboot-recovery oneshot   # or `on` to persist across multiple reboots (`off` to disarm)
```

Reboot `hee-ho` (`doas reboot` or power-cycle) and watch progress on the Pi:

```console
$ journalctl -u dnsmasq -u netboot-http -f
```

After `initrd` streams in `oneshot` mode, `netboot-recovery status` reports
`mode: off` and `last recovery boot: <timestamp> <ip>`.

## Connecting and mounting `zroot`

`hosts/netboot` runs OpenSSH with your authorized keys on user `nixos`
(passwordless `sudo`) and the same Linux 7.3 + ZFS stack as `hee-ho`. Because
each netboot generates fresh SSH host keys, jump through `raspberrypi` without
`known_hosts`:

```console
$ ssh -J raspberrypi -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null nixos@<ip>
```

If NetworkManager gets a different DHCP lease than iPXE, look up `hee-ho`'s IP
from `raspberrypi`:

```console
$ ip neigh show dev enu1u4 | grep -i 04:d9:f5:1e:d3:71
```

Mount `hee-ho`'s pools inside the recovery shell, then export and `sudo reboot`:

```console
$ sudo zpool import -f -R /mnt zroot
$ sudo mount /dev/disk/by-partlabel/disk-main-esp /mnt/boot
```

## Escape hatches and hardware notes

- **Bypass immediately:** if `hee-ho` loops on PXE fallthrough, run
  `doas systemctl stop dnsmasq` on `raspberrypi` and power-cycle `hee-ho` to
  fall back to the 60s timeout -> local disk path.
- **Firmware knobs (`my.netbootServer` in `hosts/raspberrypi/configuration.nix`):**
  - `localExitCode = "0"` if firmware expects `EFI_SUCCESS` instead of `exit 1`.
  - `ipxeBinary = "ipxe.efi"` to use iPXE's native NIC drivers instead of SNP.
  - `debug = true` to temporarily enable `dnsmasq`'s `log-dhcp` (off by default
    to limit SD card writes).
- **Moving `hee-ho` off `eno2`:** `enp6s0`/`enp7s0` are already in `clientMacs`.
  If the uplink moves to a Realtek `r8169` NIC needing `rtl_nic/*` blobs,
  re-enable `hardware.enableRedistributableFirmware` in
  `hosts/netboot/configuration.nix`.
- **Moving `raspberrypi`'s USB NIC:** `enu1u4` is port-topology-based; update
  `my.netbootServer.interface` if moved to another USB port.
