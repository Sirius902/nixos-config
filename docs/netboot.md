# Netboot recovery

Staging the recovery image, toggling `raspberrypi`'s netboot server, and
rescuing `hee-ho` over SSH when local disk fails to boot.

## Modes

Configured via `my.netbootServer` in `hosts/raspberrypi/configuration.nix`:

- **`off` (default, including after Pi reboots):** falls through to local disk;
  `netboot-http.service` stays stopped.
- **`oneshot`:** serves `hosts/netboot` once, then resets to `off` and stops
  `netboot-http.service` after `initrd` finishes streaming.
- **`on`:** serves `hosts/netboot` across `hee-ho` reboots until disarmed with
  `off` (or until `raspberrypi` reboots).

## Staging the recovery image

Build and push `hosts/netboot` (`x86_64-linux`) from an `x86_64-linux` host (or
one with an `x86_64-linux` remote builder):

```console
$ just deploy-netboot
```

Override the SSH target with `PI_HOST` (default: `raspberrypi`). Deployment
atomically swaps `/var/lib/netboot/image` and prunes old releases. Keep
~1.2 GiB free on `raspberrypi`'s `/var` (~560 MiB per release).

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

`hosts/netboot` runs OpenSSH with your authorized keys on `nixos`, using the
same kernel and ZFS stack as `hee-ho`. Each boot generates ephemeral SSH host
keys, so jump through `raspberrypi` without recording `known_hosts`:

```console
$ ssh -J raspberrypi -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null nixos@<ip>
```

If NetworkManager gets a different DHCP lease than iPXE, look up the client IP
on `raspberrypi` using the interface and MAC from `my.netbootServer`:

```console
$ ip neigh show dev <iface> | grep -i <mac>
```

Mount a scratch `tmpfs` at `/mnt` and import `zroot` (and `data` if needed)
inside the recovery shell. Because `zroot`'s system datasets (`nix`, `persist`,
`var/*`, `tmp`) use `mountpoint=legacy`, mount the ones you need explicitly,
then unmount, export, and reboot:

```console
$ sudo mount --mkdir -t tmpfs none /mnt
$ sudo zpool import -f -R /mnt zroot
$ sudo mount --mkdir /dev/disk/by-partlabel/disk-main-esp /mnt/boot
$ sudo mount --mkdir -t zfs zroot/persist /mnt/persist   # repeat for nix, var/lib, etc. as needed
# ...
$ sudo umount -R /mnt && sudo zpool export -a && sudo reboot
```

## Troubleshooting and knobs

- **Bypass immediately:** if `hee-ho` loops on netboot fallthrough, run
  `doas systemctl stop dnsmasq` on `raspberrypi` and power-cycle `hee-ho`
  (local disk boots after the firmware PXE timeout).
- **Firmware knobs (`my.netbootServer` in `hosts/raspberrypi/configuration.nix`):**
  - `localExitCode = "0"` if firmware expects `EFI_SUCCESS` instead of `exit 1`.
  - `ipxeBinary = "ipxe.efi"` to use iPXE's native NIC drivers instead of SNP.
  - `debug = true` to temporarily enable `dnsmasq`'s `log-dhcp`.
- **Changing NICs:** add any new client MAC to `my.netbootServer.clientMacs`.
  If the uplink moves to a NIC needing redistributable firmware blobs (e.g.,
  `r8169` / `rtl_nic/*`), set
  `hardware.enableRedistributableFirmware = lib.mkForce true;` in
  `hosts/netboot/configuration.nix` (`netboot-minimal.nix` sets it to `false`
  at `mkOverride 70`). If `raspberrypi`'s interface name changes (e.g., moving
  a USB NIC to another port), update `my.netbootServer.interface`.
