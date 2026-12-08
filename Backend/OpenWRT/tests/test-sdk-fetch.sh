#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

backend_dir=$(cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir "$tmp/bin"
export FIXTURE="$tmp/sdk" REQUESTS="$tmp/requests" DRIVE_MODE=good MIRROR_MODE=good
export PATH="$tmp/bin:$PATH"

cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
while (($# > 1)); do
    case "$1" in
      --output) dest=$2; shift 2 ;;
      *) shift ;;
    esac
done
printf '%s\n' "$1" >> "$REQUESTS"
case "$1" in
    https://drive.usercontent.google.com/*)
        case "$DRIVE_MODE" in
            good) cp "$FIXTURE" "$dest" ;;
            html) printf '<html>Sign in</html>\n' > "$dest" ;;
            wrong) tr 'a' 'z' < "$FIXTURE" > "$dest" ;;
        esac ;;
    *)
        if [[ "$MIRROR_MODE" == good ]]; then
            cp "$FIXTURE" "$dest"
        else
            tr 'a' 'z' < "$FIXTURE" > "$dest"
        fi ;;
esac
STUB
chmod +x "$tmp/bin/curl"
printf '%s\n' 'a verified SDK fixture' > "$FIXTURE"
sha=$(sha256sum "$FIXTURE"); sha=${sha%% *}
size=$(stat -c %s "$FIXTURE")
dest="$tmp/cache.tar.zst"
run() {
    bash "$backend_dir/fetch-sdk.sh" \
        https://downloads.openwrt.org/releases/fixture/sdk.tar.zst \
        "$dest" "$sha" "$size" "${1:-}"
}
drive_id=fixture-0123456789-abcdefgh
run "$drive_id"
cmp "$dest" "$FIXTURE"
[[ $(wc -l < "$REQUESTS") == 1 ]]
grep -q '^https://drive.usercontent.google.com/' "$REQUESTS"

# A good cache is reused without a network request.
run "$drive_id"
[[ $(wc -l < "$REQUESTS") == 1 ]]

# Sign-in pages and same-size corrupt Drive payloads both use the fallback.
for DRIVE_MODE in html wrong; do
    : > "$REQUESTS"
    printf 'stale' > "$dest"
    run "$drive_id"
    cmp "$dest" "$FIXTURE"
    [[ $(wc -l < "$REQUESTS") == 2 ]]
    grep -q '^https://openbsd.c3sl.ufpr.br/' "$REQUESTS"
done

# An unreadable or modified mirror must not install a new SDK.
rm "$dest"
MIRROR_MODE=wrong
if run "$drive_id"; then
    echo "Expected failed verification" >&2
    exit 1
fi
[[ ! -e "$dest" ]]
echo "Drive, cache, fallback and bad-checksum checks passed."
