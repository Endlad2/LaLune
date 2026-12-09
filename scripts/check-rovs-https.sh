#!/bin/sh
# Run inside the Linux network namespace of a connected LaLuneManager.
set -eu

interface=${1:-csqtt0}
test -e "/sys/class/net/$interface/tun_flags" || {
    echo "Missing TUN interface: $interface" >&2
    exit 1
}
for host in www.youtube.com www.google.com example.com; do
    result=$(curl --ipv4 --noproxy '*' --interface "if!$interface" \
        --location --fail --silent --show-error --max-time 45 \
        --output /dev/null --write-out '%{http_code} %{size_download}' \
        "https://$host/")
    printf '%s %s\n' "$host" "$result"
    case "$result" in
        2[0-9][0-9]' '[1-9]*) ;;
        *) exit 1 ;;
    esac
done
