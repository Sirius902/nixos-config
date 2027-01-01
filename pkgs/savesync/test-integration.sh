#!/usr/bin/env bash
set -euo pipefail

CLIENT="$1"
SERVER="$2"
PLATFORM="$3"

work=$(mktemp -d)
server_pid=""
cleanup() {
  if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

tok_a="integration-token-a"
tok_b="integration-token-b"
hash_a=$(printf '%s' "$tok_a" | sha256sum | cut -d' ' -f1)
hash_b=$(printf '%s' "$tok_b" | sha256sum | cut -d' ' -f1)

cat > "$work/tokens.json" <<EOF
{"sirius-lee":"$hash_a","steamdeck":"$hash_b"}
EOF

printf '%s\n' "$tok_a" > "$work/tok-a"
printf '%s\n' "$tok_b" > "$work/tok-b"
chmod 0600 "$work/tok-a" "$work/tok-b"

start_server() {
  local data_dir="$1"
  local cfg_path="$2"
  local log_path="$3"

  cat > "$cfg_path" <<EOF
data_dir = "$data_dir"
listen_addr = "127.0.0.1:0"
port = 0
allowed_hosts = ["127.0.0.1:0"]
min_free_bytes = 0

[auth]
tokens_file = "$work/tokens.json"

[retention]
keep_revisions = 1
keep_days = 0
keep_conflict_days = 0
blob_grace_secs = 0
EOF

  "$SERVER" serve --config "$cfg_path" > /dev/null 2> "$log_path" &
  server_pid=$!

  local port=""
  for _ in $(seq 1 50); do
    if grep -q 'savesync-server: listening on ' "$log_path"; then
      port=$(sed -n 's/^savesync-server: listening on 127\.0\.0\.1://p' "$log_path" | head -n1)
      break
    fi
    sleep 0.1
  done
  if [ -z "$port" ]; then
    cat "$log_path" >&2
    exit 1
  fi
  printf '%s' "$port"
}

stop_server() {
  if [ -n "$server_pid" ]; then
    kill -TERM "$server_pid" 2>/dev/null || true
    wait "$server_pid" || true
    server_pid=""
  fi
}

write_client_cfg() {
  local cfg="$1" url="$2" tok="$3" dir="$4"
  cat > "$cfg" <<EOF
server_url = "$url"
token_file = "$tok"
ui = "none"

[games.oblivion.roots.saves]
path = "$dir"
include = ["**/*"]
exclude = ["*.bak", "*.tmp"]
EOF
}

port_a=$(start_server "$work/srv-a" "$work/srv-a.toml" "$work/srv-a.log")
url_a="http://127.0.0.1:$port_a"

# Verify DNS-rebinding & CSRF defenses on the real server binary.
code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: evil.com:$port_a" -H "X-Savesync-Client: 1" "$url_a/api/v1/whoami")
[ "$code" = "421" ] || { echo "expected 421 on bad Host, got $code" >&2; exit 1; }

code=$(curl -s -o /dev/null -w '%{http_code}' -H "Origin: http://evil.com" -H "X-Savesync-Client: 1" -H "Authorization: Bearer $tok_a" "$url_a/api/v1/whoami")
[ "$code" = "403" ] || { echo "expected 403 on Origin, got $code" >&2; exit 1; }

code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok_a" "$url_a/api/v1/whoami")
[ "$code" = "403" ] || { echo "expected 403 without X-Savesync-Client, got $code" >&2; exit 1; }

mkdir -p "$work/dev-a/Saves" "$work/dev-b/Saves"
write_client_cfg "$work/cfg-a.toml" "$url_a" "$work/tok-a" "$work/dev-a/Saves"
write_client_cfg "$work/cfg-b.toml" "$url_a" "$work/tok-b" "$work/dev-b/Saves"

# Static C shim env preservation + anti-spoofing + SAVESYNC_DISABLE bypass (Linux).
if [ "$PLATFORM" = "linux" ]; then
  env_dump="$work/env-dump"
  # shellcheck disable=SC2016
  LD_PRELOAD="fake-steam-overlay.so" \
  LD_LIBRARY_PATH="/fake/steam/runtime" \
  SAVESYNC_DISABLE=1 \
    "$CLIENT" --config "$work/cfg-a.toml" --state-dir "$work/state-a" \
      run oblivion -- bash -c 'printf "%s|%s|%s\n" "${LD_PRELOAD:-}" "${LD_LIBRARY_PATH:-}" "${SAVESYNC_ORIG_LD_PRELOAD:-}" > "$1"' _ "$env_dump"
  [ "$(cat "$env_dump")" = "fake-steam-overlay.so|/fake/steam/runtime|" ] || {
    echo "shim failed to preserve loader env: $(cat "$env_dump")" >&2
    exit 1
  }

  # Ambient SAVESYNC_ORIG_LD_PRELOAD must not be injected when LD_PRELOAD is unset.
  # shellcheck disable=SC2016
  env -u LD_PRELOAD SAVESYNC_ORIG_LD_PRELOAD="spoofed.so" SAVESYNC_ORIG_LD_PRELOAD_SET="1" SAVESYNC_DISABLE=1 \
    "$CLIENT" --config "$work/cfg-a.toml" --state-dir "$work/state-a" \
      run oblivion -- bash -c 'printf "%s\n" "${LD_PRELOAD:-}" > "$1"' _ "$env_dump"
  [ -z "$(cat "$env_dump")" ] || {
    echo "ambient SAVESYNC_ORIG_LD_PRELOAD leaked into child: $(cat "$env_dump")" >&2
    exit 1
  }

  # Zenity helper must parse UTF-8 argv even when Steam forces LC_ALL=C or a
  # foreign LOCALE_ARCHIVE; unset display vars so no real GUI window opens.
  zenity_helper="$(dirname "$(dirname "$CLIENT")")/libexec/savesync/zenity-helper"
  [ -x "$zenity_helper" ] || {
    echo "missing zenity-helper at $zenity_helper" >&2
    exit 1
  }
  set +e
  zenity_out=$(env -u DISPLAY -u WAYLAND_DISPLAY LC_ALL=C LOCALE_ARCHIVE=/nonexistent \
    "$zenity_helper" --question --title="savesync — test" --text="test" 2>&1)
  zenity_rc=$?
  set -e
  if [ "$zenity_rc" -ne 1 ] || ! printf '%s' "$zenity_out" | grep -q "Failed to open display"; then
    echo "zenity-helper failed UTF-8 option parsing under LC_ALL=C (rc=$zenity_rc): $zenity_out" >&2
    exit 1
  fi

  # Gamescope STEAM_GAME helper must decode Steam AppIDs and 64-bit shortcut IDs.
  stamp_bin="$(dirname "$(dirname "$CLIENT")")/libexec/savesync/stamp-steam-game"
  [ -x "$stamp_bin" ] || {
    echo "missing stamp-steam-game at $stamp_bin" >&2
    exit 1
  }
  [ "$(env -u SteamAppId -u STEAM_COMPAT_APP_ID -u SteamGameId SteamAppId=22330 "$stamp_bin" --print-appid)" = "22330" ]
  [ "$(env -u SteamAppId -u STEAM_COMPAT_APP_ID -u SteamGameId STEAM_COMPAT_APP_ID=335300 "$stamp_bin" --print-appid)" = "335300" ]
  [ "$(env -u SteamAppId -u STEAM_COMPAT_APP_ID -u SteamGameId SteamAppId=0 SteamGameId=14143842444139036672 "$stamp_bin" --print-appid)" = "3293119940" ]
  [ "$(env -u SteamAppId -u STEAM_COMPAT_APP_ID -u SteamGameId "$stamp_bin" --print-appid)" = "0" ]
fi

# End-to-end sync + conflict + server migration through the packaged binaries.
printf 'ess-v1' > "$work/dev-a/Saves/Save 1.ess"
printf 'obse-v1' > "$work/dev-a/Saves/Save 1.obse"
printf 'ignored' > "$work/dev-a/Saves/Save 1.bak"
touch -d '@1700000123' "$work/dev-a/Saves/Save 1.ess" "$work/dev-a/Saves/Save 1.obse"

"$CLIENT" --config "$work/cfg-a.toml" --state-dir "$work/state-a" run oblivion -- true
"$CLIENT" --config "$work/cfg-b.toml" --state-dir "$work/state-b" pull oblivion

[ "$(cat "$work/dev-b/Saves/Save 1.ess")" = "ess-v1" ]
[ "$(cat "$work/dev-b/Saves/Save 1.obse")" = "obse-v1" ]
[ ! -e "$work/dev-b/Saves/Save 1.bak" ]

# Conflict resolution (Keep Local) + backup-db migration to a second server instance.
printf 'ess-a' > "$work/dev-a/Saves/Save 1.ess"
printf 'ess-b' > "$work/dev-b/Saves/Save 1.ess"
"$CLIENT" --config "$work/cfg-a.toml" --state-dir "$work/state-a" push oblivion
SAVESYNC_TEST_CONFLICT=keep_local \
  "$CLIENT" --config "$work/cfg-b.toml" --state-dir "$work/state-b" push oblivion

mkdir -p "$work/srv-b"
"$SERVER" backup-db --config "$work/srv-a.toml" --dest "$work/srv-b/db.sqlite"
cp -R "$work/srv-a/blobs" "$work/srv-b/blobs"
stop_server

port_b=$(start_server "$work/srv-b" "$work/srv-b.toml" "$work/srv-b.log")
url_b="http://127.0.0.1:$port_b"
write_client_cfg "$work/cfg-a.toml" "$url_b" "$work/tok-a" "$work/dev-a/Saves"
"$CLIENT" --config "$work/cfg-a.toml" --state-dir "$work/state-a" pull oblivion
[ "$(cat "$work/dev-a/Saves/Save 1.ess")" = "ess-b" ]

"$SERVER" gc --config "$work/srv-b.toml"
stop_server
