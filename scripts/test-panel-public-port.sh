#!/usr/bin/env bash
set -euo pipefail
dir=$(cd -- "$(dirname -- "$0")/.." && pwd)
source "$dir/Frontend/updater/panel-https.inc"
env_file=$(mktemp)
trap 'rm -f -- "$env_file"' EXIT
[[ $(panel_public_port "" "$env_file" 22 8080) == 443 ]]
[[ $(panel_public_port 8443 "$env_file" 22 8080) == 8443 ]]
printf 'PANEL_PUBLIC_URL=https://example.com:9443\n' > "$env_file"
[[ $(panel_public_port "" "$env_file" 22 8080) == 9443 ]]
[[ $(panel_public_port 65535 "$env_file" 22 8080) == 65535 ]]
for invalid in 80 22 8080 0 65536 01 '443;echo'; do
  if panel_public_port "$invalid" "$env_file" 22 8080 2>/dev/null; then
    echo "Unexpected acceptance: $invalid" >&2
    exit 1
  fi
done
echo 'Panel public port: 11 cases passed'
