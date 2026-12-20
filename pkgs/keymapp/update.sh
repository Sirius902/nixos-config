#!/usr/bin/env nix-shell
#!nix-shell -i bash -p coreutils curl gitMinimal jq nix
# shellcheck shell=bash

set -euo pipefail

base_url="https://downloads.zsa.io"
repo_root="$(git rev-parse --show-toplevel)"
sources_file=pkgs/keymapp/sources.json

curl_opts=(
  --silent
  --show-error
  --fail
  --proto '=https'
  --tlsv1.2
  --connect-timeout 15
  --max-time 60
)

old_version="$(jq --exit-status --raw-output '
  .version
  | select(type == "string" and test("^[0-9]+(\\.[0-9]+)+$"))
' "$repo_root/$sources_file")"

resolve_latest() {
  local channel="$1"
  local suffix="$2"
  local url pattern
  url="$(curl "${curl_opts[@]}" --head --output /dev/null --write-out '%{redirect_url}' "$base_url/keymapp/latest/$channel")"
  pattern="^https://downloads\\.zsa\\.io/files/keymapp/([0-9]+(\\.[0-9]+)+)/Keymapp_([0-9]+(\\.[0-9]+)+)_${suffix}$"
  if [[ ! "$url" =~ $pattern ]] || [[ "${BASH_REMATCH[1]}" != "${BASH_REMATCH[3]}" ]]; then
    echo "error: $base_url/keymapp/latest/$channel redirects to unexpected URL '$url'" >&2
    exit 1
  fi
  printf '%s\t%s\n' "${BASH_REMATCH[1]}" "$url"
}

prefetch_sri() {
  local url="$1"
  nix --extra-experimental-features nix-command store prefetch-file \
    --json --hash-type sha256 "$url" |
    jq --exit-status --raw-output '
      .hash
      | select(type == "string" and test("^sha256-[A-Za-z0-9+/]+=*$"))
    '
}

explicit_version="${1:-}"
if [[ -n "$explicit_version" ]]; then
  if [[ ! "$explicit_version" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    echo "error: invalid version: $explicit_version" >&2
    exit 1
  fi
  version="$explicit_version"
  linux_url="$base_url/files/keymapp/$version/Keymapp_${version}_amd64.deb"
  darwin_url="$base_url/files/keymapp/$version/Keymapp_${version}_universal.dmg"
else
  linux_resolved="$(resolve_latest linux-x64-deb 'amd64\.deb')"
  darwin_resolved="$(resolve_latest macos-universal 'universal\.dmg')"
  IFS=$'\t' read -r linux_version linux_url <<<"$linux_resolved"
  IFS=$'\t' read -r darwin_version darwin_url <<<"$darwin_resolved"
  if [[ "$linux_version" != "$darwin_version" ]]; then
    echo "error: platform versions disagree (linux=$linux_version, darwin=$darwin_version)" >&2
    exit 1
  fi
  version="$linux_version"

  if [[ "$old_version" == "$version" ]] && jq --exit-status \
    --arg linux_url "$linux_url" \
    --arg darwin_url "$darwin_url" '
      .platforms["x86_64-linux"].url == $linux_url
      and .platforms["aarch64-darwin"].url == $darwin_url
      and .platforms["x86_64-darwin"].url == $darwin_url
    ' "$repo_root/$sources_file" >/dev/null; then
    echo "keymapp is already at $version."
    exit 0
  fi
fi

linux_hash="$(prefetch_sri "$linux_url")"
darwin_hash="$(prefetch_sri "$darwin_url")"

sources="$(jq --null-input \
  --arg version "$version" \
  --arg linux_url "$linux_url" \
  --arg linux_hash "$linux_hash" \
  --arg darwin_url "$darwin_url" \
  --arg darwin_hash "$darwin_hash" '
  {
    version: $version,
    platforms: {
      "aarch64-darwin": {url: $darwin_url, hash: $darwin_hash},
      "x86_64-darwin": {url: $darwin_url, hash: $darwin_hash},
      "x86_64-linux": {url: $linux_url, hash: $linux_hash}
    }
  }
')"

if [[ "$sources" == "$(<"$repo_root/$sources_file")" ]]; then
  echo "keymapp is already at $version."
  exit 0
fi

sources_temp="$(mktemp "$repo_root/pkgs/keymapp/.sources.json.XXXXXX")"
trap 'rm -f "$sources_temp"' EXIT
printf '%s\n' "$sources" >"$sources_temp"
mv "$sources_temp" "$repo_root/$sources_file"

if [[ "$old_version" == "$version" ]]; then
  git -C "$repo_root" commit --only \
    --message "keymapp: refresh $version pins" \
    -- "$sources_file"
else
  git -C "$repo_root" commit --only \
    --message "keymapp: $old_version -> $version" \
    --message "Changelog: $base_url/keymapp/$version/" \
    -- "$sources_file"
fi
