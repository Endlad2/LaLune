#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Assemble the release asset set from already-built tag artifacts.
set -euo pipefail

set -euo pipefail
mkdir -p release/assets
for asset in lalune-soar-{linux-x86_64,linux-aarch64,macos-x86_64,macos-aarch64,windows-x86_64.exe}; do
  test -s "release/soar/$asset"
  cp "release/soar/$asset" release/assets/
done
awk -F '"' '/^version = "/ { print $2; exit }' Core/Soar/Cargo.toml > release/assets/LATEST.Soar
test -s release/assets/LATEST.Soar
for asset in lalune-jorey-{linux-x86_64,linux-aarch64,macos-x86_64,macos-aarch64,windows-x86_64.zip}; do
  test -s "release/jorey/$asset"
  cp "release/jorey/$asset" release/assets/
done
sed -n 's/^version = "\([^"]*\)"/\1/p' Core/Jorey/Cargo.toml > release/assets/LATEST.Jorey
test -s release/assets/LATEST.Jorey
# rpcd exec handlers must be executable after extraction on OpenWrt.
chmod 0755 Installer/luci-app-lalune/root/usr/libexec/rpcd/lalune
tar --mode='u+rwX,go+rX' -czf release/assets/luci-app-lalune.tar.gz -C Installer/luci-app-lalune/root usr www
cp release/windows/LaLune-Windows.zip release/assets/
cp release/windows/Backend-Windows.zip release/assets/
cp release/windows/Installer-Windows.zip release/assets/
cp release/linux/LaLune-Linux.zip release/assets/
cp release/linux/Backend-Linux.zip release/assets/
cp release/linux-arm64/LaLune-Linux.zip release/assets/LaLune-Linux-arm64.zip
cp release/linux-arm64/Backend-Linux.zip release/assets/Backend-Linux-arm64.zip
cp release/linux-arm64/tots-client-aarch64-unknown-linux-gnu.tar.gz release/assets/
for directory in release/linux release/linux-arm64; do
  cp "$directory"/*.deb "$directory"/*.rpm release/assets/
done
test "$(find release/assets -maxdepth 1 -name '*.deb' | wc -l)" -eq 2
test "$(find release/assets -maxdepth 1 -name '*.rpm' | wc -l)" -eq 2
cp release/linux/tots-client-x86_64-unknown-linux-gnu.tar.gz release/assets/
cp release/windows/tots-client-x86_64-pc-windows-msvc.zip release/assets/
cp release/android/tots-android-multiabi.zip release/assets/
cp release/openwrt/lalune-openwrt-backend release/assets/
cp release/openwrt/lalune-openwrt-cores-aarch64.zip release/assets/
cp release/openwrt-ramips/lalune-openwrt-backend-ramips release/assets/
cp release/openwrt-ramips/lalune-openwrt-cores-ramips.zip release/assets/
cp release/openwrt-ramips/lalune-openwrt-backend-ramips-lean release/assets/
for core in csqtt-client csqttr-client csqtt-219 tots-openwrt rovs-client lalune-soar; do
  cp "release/openwrt-ramips/$core-ramips" release/assets/
done
for abi in x86_64 i386 armv7 armv5 mips; do
  cp "release/openwrt-multi/lalune-openwrt-backend-$abi" release/assets/
  cp "release/openwrt-multi/lalune-openwrt-cores-$abi.zip" release/assets/
done
cp release/android/LaLune-Android.apk release/assets/
cp release/token-fetcher/LaLuneTokenFetcher_Windows.zip release/assets/
cp release/token-fetcher/LaLuneTokenFetcher_Linux.zip release/assets/
test -s release/ios/LaLune.ipa
for name in LaLune-macOS.zip LaLune-macOS.dmg MacOS-core.zip tots-client-aarch64-apple-darwin.tar.gz; do
  test -s "release/macos/$name"
done
for asset in release/ios/* release/macos/*; do
  test ! -e "release/assets/${asset##*/}"
  cp "$asset" release/assets/
done

python - <<'PY'
import hashlib, zipfile
from pathlib import Path
root = Path("release/assets")
for platform, helper in [
    ("Linux", "lalune-wb-chat-login"),
    ("Windows", "lalune-wb-chat-login.exe"),
]:
    with zipfile.ZipFile(root / f"LaLune-{platform}.zip") as archive:
        entry = archive.getinfo(helper)
        if not entry.file_size or (platform == "Linux" and not (entry.external_attr >> 16) & 0o111):
            raise SystemExit(f"Empty or non-executable WB login helper in {platform} bundle")
for archive_name, core_name in [
    ("LaLune-Windows.zip", "lalune-soar.exe"),
    ("Backend-Windows.zip", "lalune-soar.exe"),
    ("LaLune-Linux.zip", "lalune-soar"),
    ("Backend-Linux.zip", "lalune-soar"),
    ("LaLune-Linux-arm64.zip", "lalune-soar"),
    ("Backend-Linux-arm64.zip", "lalune-soar"),
]:
    with zipfile.ZipFile(root / archive_name) as archive:
        entry = archive.getinfo(core_name)
        assert entry.file_size and (entry.external_attr >> 16) & 0o111, (archive_name, core_name)
installer_zip = root / "Installer-Windows.zip"
with zipfile.ZipFile(installer_zip) as archive:
    names = archive.namelist()
    exe_names = [n for n in names if n.lower().endswith("lalune-installer.exe")]
    if len(exe_names) != 1:
        raise SystemExit(f"Expected exactly one installer EXE in {installer_zip}, found: {exe_names}")
    data = archive.read(exe_names[0])
    marker = b"csqtt-219.exe"
    if marker not in data:
        raise SystemExit("Installer EXE does not embed csqtt-219.exe; refusing to publish stale/broken installer")
    if b"lalune-wb-chat-login.exe" not in data:
        raise SystemExit("Installer EXE does not embed the WB login helper")
    if b"lalune-soar.exe" not in data:
        raise SystemExit("Installer EXE does not embed Soar")
    print(f"Verified installer: {exe_names[0]}, {len(data)} bytes, sha256={hashlib.sha256(data).hexdigest()}")
for path in sorted(root.iterdir()):
    print(f"{path.name}: {path.stat().st_size} bytes, sha256={hashlib.sha256(path.read_bytes()).hexdigest()}")
PY
