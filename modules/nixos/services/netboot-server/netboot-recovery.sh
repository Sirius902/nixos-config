# shellcheck shell=bash

state_dir='@stateDir@'
run_dir='/run/netboot'
tftp_dir="$run_dir/tftp"
mode_file="$run_dir/mode"
last_boot_file="$run_dir/last-boot"
autoexec_local='@autoexecLocal@'
autoexec_recovery='@autoexecRecovery@'
netboot_user='@netbootUser@'

usage() {
  cat >&2 <<'EOF'
Usage: netboot-recovery <status|on|oneshot|off>

  status    Show current netboot recovery mode, services, and staged image.
  on        Arm recovery netboot until turned off (or until Pi reboots).
  oneshot   Arm recovery netboot and auto-disarm once initrd finishes downloading.
  off       Disarm recovery netboot so the client falls through to local disk.
EOF
  exit 2
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "netboot-recovery $1 must be run as root" >&2
    exit 1
  fi
}

read_mode() {
  if [ -r "$mode_file" ]; then
    tr -d '[:space:]' < "$mode_file"
  else
    echo "uninitialized"
  fi
}

atomic_write_mode() {
  local tmp
  tmp=$(mktemp "$run_dir/.mode.XXXXXX")
  printf '%s\n' "$1" > "$tmp"
  chmod 0644 "$tmp"
  chown "$netboot_user:$netboot_user" "$tmp"
  mv -f "$tmp" "$mode_file"
}

atomic_link_autoexec() {
  local tmp="$tftp_dir/.autoexec.ipxe.$$.tmp"
  ln -sfn "$1" "$tmp"
  chown -h "$netboot_user:$netboot_user" "$tmp"
  mv -Tf "$tmp" "$tftp_dir/autoexec.ipxe"
}

check_image() {
  local img="$state_dir/image"
  local f
  for f in bzImage initrd netboot.ipxe; do
    if [ ! -s "$img/$f" ]; then
      echo "error: missing or empty $img/$f (run 'just deploy-netboot' first)" >&2
      exit 1
    fi
  done
}

arm() {
  local target_mode=$1
  require_root "$target_mode"
  check_image
  if [ ! -d "$tftp_dir" ]; then
    echo "error: $tftp_dir does not exist (check netboot-init.service)" >&2
    exit 1
  fi

  local prev_mode
  prev_mode=$(read_mode)
  atomic_write_mode "$target_mode"

  if ! systemctl start netboot-http.service; then
    if [ "$prev_mode" = "on" ] || [ "$prev_mode" = "oneshot" ]; then
      atomic_write_mode "$prev_mode"
    else
      atomic_write_mode off
      atomic_link_autoexec "$autoexec_local"
    fi
    echo "error: failed to start netboot-http.service" >&2
    exit 1
  fi

  atomic_link_autoexec "$autoexec_recovery"
  if [ "$target_mode" = "oneshot" ]; then
    echo "Recovery netboot armed (oneshot): will auto-disarm after initrd download completes."
  else
    echo "Recovery netboot armed (on): run 'doas netboot-recovery off' when finished."
  fi
}

disarm() {
  require_root off
  if [ -d "$tftp_dir" ]; then
    atomic_link_autoexec "$autoexec_local"
    atomic_write_mode off
  fi
  systemctl stop netboot-http.service
  echo "Recovery netboot disarmed (off)."
}

show_status() {
  local mode autoexec_target autoexec_label dnsmasq_state http_state
  mode=$(read_mode)
  if [ -L "$tftp_dir/autoexec.ipxe" ]; then
    autoexec_target=$(readlink "$tftp_dir/autoexec.ipxe")
    if [ "$autoexec_target" = "$autoexec_local" ]; then
      autoexec_label="local ($autoexec_target)"
    elif [ "$autoexec_target" = "$autoexec_recovery" ]; then
      autoexec_label="recovery ($autoexec_target)"
    else
      autoexec_label="$autoexec_target"
    fi
  else
    autoexec_label="missing"
  fi

  dnsmasq_state=$(systemctl is-active dnsmasq.service || true)
  http_state=$(systemctl is-active netboot-http.service || true)

  printf 'mode:               %s\n' "$mode"
  printf 'autoexec:           %s\n' "$autoexec_label"
  printf 'dnsmasq.service:    %s\n' "$dnsmasq_state"
  printf 'netboot-http:       %s\n' "$http_state"

  local img="$state_dir/image"
  if [ -s "$img/bzImage" ] && [ -s "$img/initrd" ] && [ -s "$img/netboot.ipxe" ]; then
    local size
    size=$(du -shL "$img" | cut -f1)
    printf 'staged image:       ready (%s at %s)\n' "$size" "$(readlink -f "$img")"
    if [ -r "$img/revision" ]; then
      while IFS= read -r line; do
        printf '  %s\n' "$line"
      done < "$img/revision"
    fi
  else
    printf 'staged image:       missing (%s — run '\''just deploy-netboot'\'')\n' "$img"
  fi

  if [ -r "$last_boot_file" ]; then
    printf 'last recovery boot: %s\n' "$(cat "$last_boot_file")"
  else
    printf 'last recovery boot: none since boot\n'
  fi
}

if [ "$#" -gt 1 ]; then
  usage
fi

case "${1:-status}" in
  status) show_status ;;
  on) arm on ;;
  oneshot) arm oneshot ;;
  off) disarm ;;
  *) usage ;;
esac
