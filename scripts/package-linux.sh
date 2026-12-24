#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Run on a native Linux runner after build.py and ToTS have completed.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${PACKAGE_VERSION:?}" "${PACKAGE_ARCH:?}" "${PACKAGE_BUILD:?}"
case "$PACKAGE_ARCH" in
    amd64) rpm_arch=x86_64; asset=client-linux-x86_64; machine='Advanced Micro Devices X86-64' ;;
    arm64) rpm_arch=aarch64; asset=client-linux-arm64; machine='AArch64' ;;
    *) echo "Unsupported full desktop architecture: $PACKAGE_ARCH" >&2; exit 1 ;;
esac
test "$(uname -m)" = "$rpm_arch"
[[ "$PACKAGE_VERSION" =~ ^[0-9]+([.][0-9]+)+(-[0-9a-f]+)?$ ]]
[[ "$PACKAGE_BUILD" =~ ^[0-9a-f]{40}$ ]]
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
root="$tmp/root"
prefix="$root/usr/lib/lalune"
mkdir -p "$prefix/app" "$prefix/cores" "$root/usr/bin" "$root/usr/share/applications" "$root/usr/share/pixmaps" "$root/usr/share/doc/lalune"
unzip -q Output/LaLune-Linux.zip -d "$prefix/app"
unzip -q Output/Backend-Linux.zip -d "$prefix"
chmod 755 "$prefix/LaLuneManager" "$prefix/app/LaLune" "$prefix/app/lalune-wb-chat-login" "$prefix/app/lalune-max-turn"
install -m 755 Installer/linux/lalune "$root/usr/bin/lalune"
install -m 644 icon.png "$root/usr/share/pixmaps/lalune.png"
cat > "$root/usr/share/applications/lalune.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=LaLune
Comment=LaLune VPN Client
Exec=/usr/bin/lalune
Icon=lalune
Terminal=false
Categories=Network;VPN;
StartupNotify=true
StartupWMClass=lalune
DESKTOP
printf '%s\n' "$PACKAGE_BUILD" > "$prefix/PACKAGE_BUILD"
# Exact reviewed release tags live in the core manifests; every download is
# verified against the pinned SHA-256 and size.
csqtt=$(python3 -c 'import json; print(json.load(open("Core/csqtt-core/release.json"))["tag"])')
csqtt219=$(python3 -c 'import json; print(json.load(open("Core/csqtt-core/release-2.1.9.json"))["tag"])')
csqttr=$(python3 -c 'import json; print(json.load(open("Core/csqttr-core/release.json"))["tag"])')
tots_version=$(python3 -c 'import json; print(json.load(open("Core/ToTS/release.json"))["commit"])')
cores="$prefix/cores"
python3 scripts/fetch-core-asset.py csqtt-core "$asset" "$cores/csqtt-core"
python3 scripts/fetch-core-asset.py csqtt-219 "$asset" "$cores/csqtt-219"
python3 scripts/fetch-core-asset.py csqttr-core "$asset" "$cores/csqttr-core"
python3 scripts/fetch-core-asset.py RoVS "$asset" "$cores/rovs-core"
python3 scripts/fetch-core-asset.py ToTS "tots-client-$rpm_arch-unknown-linux-gnu.tar.gz" "$tmp/tots.tar.gz"
mkdir -p "$tmp/tots-unpack"
tar -xzf "$tmp/tots.tar.gz" -C "$tmp/tots-unpack"
tots_bin="$(find "$tmp/tots-unpack" -type f -name tots-client -print -quit)"
test -n "$tots_bin"
install -m 755 "$tots_bin" "$cores/tots-client"
install -m 755 "Output/lalune-jorey-linux-$rpm_arch" "$cores/lalune-jorey"
sed -n 's/^version = "\([^"]*\)"/\1/p' Core/Jorey/Cargo.toml > "$cores/LATEST.Jorey"
test -s "$cores/LATEST.Jorey"
install -m 755 "Output/lalune-soar-linux-$rpm_arch" "$cores/lalune-soar"
awk -F '"' '/^version = "/ { print $2; exit }' Core/Soar/Cargo.toml > "$cores/LATEST.Soar"
test -s "$cores/LATEST.Soar"
printf '%s\n' "$csqtt" > "$cores/LATEST.Csqtt"
printf '%s\n' "$csqtt219" > "$cores/LATEST.CSQTT-2.1.9"
printf '%s\n' "$csqttr" > "$cores/LATEST.CSQTTR"
python3 -c 'import json; print(json.load(open("Core/RoVS/release.json"))["tag"])' > "$cores/LATEST.RoVS"
printf '%s\n' "$tots_version" > "$cores/LATEST.ToTS"
chmod 755 "$cores/"*-core "$cores/csqtt-219" "$cores/tots-client"
# Reject mixed-architecture bundles, including compressed embedded VK helper.
gzip -dc "Backend/Desktop/assets/token-fetcher-linux-$PACKAGE_ARCH.gz" > "$tmp/token-fetcher"
for binary in "$prefix/LaLuneManager" "$prefix/app/LaLune" "$prefix/app/lalune-wb-chat-login" "$prefix/app/lalune-max-turn" "$cores/csqtt-core" "$cores/csqtt-219" "$cores/csqttr-core" "$cores/rovs-core" "$cores/tots-client" "$cores/lalune-jorey" "$cores/lalune-soar" "$tmp/token-fetcher" "$prefix/app/lib/"*.so; do
    test -s "$binary"
    readelf -h "$binary" | grep -F "$machine" >/dev/null || { echo "Wrong ELF architecture: $binary" >&2; exit 1; }
done
doc="$root/usr/share/doc/lalune"
cp LICENSE "$doc/copyright"
cp NOTICE "$doc/NOTICE"
cp -r LICENSES "$doc/LICENSES"
cp "$tmp/tots-unpack/LICENSE" "$doc/ToTS-LICENSE"
cp "$tmp/tots-unpack/NOTICE" "$doc/ToTS-NOTICE"
cat > "$doc/bundled-sources.txt" <<SOURCES
LaLune: https://github.com/Endlad2/LaLune/tree/$PACKAGE_BUILD
CSQTT: https://github.com/Endlad2/csqtt-core/tree/$csqtt
CSQTT 2.1.9: https://github.com/Endlad2/csqtt-core/tree/$csqtt219
CSQTTR: https://github.com/Endlad2/csqttr-core/tree/$csqttr
RoVS: https://github.com/Endlad2/RoVS/tree/$(cat "$cores/LATEST.RoVS")
ToTS: https://github.com/Endlad2/ToTS/tree/$tots_version
SOURCES
# DEB/RPM include the same complete payload and no downloading maintainer scripts.
mkdir "$root/DEBIAN"
cat > "$root/DEBIAN/control" <<CONTROL
Package: lalune
Version: $PACKAGE_VERSION
Architecture: $PACKAGE_ARCH
Maintainer: LaLune contributors <https://github.com/Endlad2/LaLune>
Installed-Size: $(du -sk "$root" | cut -f1)
Section: net
Priority: optional
Depends: libc6 (>= 2.35), libgtk-3-0 | libgtk-3-0t64, libglib2.0-0 | libglib2.0-0t64, libstdc++6, libgcc-s1, liblzma5, libssl3 | libssl3t64, pkexec | policykit-1, iproute2, iptables, passwd, util-linux, bash, ca-certificates
Homepage: https://github.com/Endlad2/LaLune
Description: LaLune desktop VPN client with bundled protocol cores
 Includes the Flutter desktop UI, backend, and all Linux protocol executables.
CONTROL
deb="$PWD/Output/LaLune-linux-$PACKAGE_ARCH.deb"
dpkg-deb --root-owner-group --build "$root" "$deb"
rm -r "$root/DEBIAN"
rpm_top="$tmp/rpm"
mkdir -p "$rpm_top"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}
rpm_version="${PACKAGE_VERSION%%-*}"
rpm_release=1
if [[ "$PACKAGE_VERSION" == *-* ]]; then rpm_release="0.${PACKAGE_VERSION#*-}"; fi
cat > "$rpm_top/SPECS/lalune.spec" <<SPEC
# Keep the RPM file tree identical to the DEB payload.
%global _build_id_links none
%global debug_package %{nil}
%global __os_install_post %{nil}
Name: lalune
Version: $rpm_version
Release: $rpm_release
Summary: LaLune desktop VPN client with bundled protocol cores
License: Apache-2.0 AND GPL-3.0-only AND PolyForm-Noncommercial-1.0.0
URL: https://github.com/Endlad2/LaLune
BuildArch: $rpm_arch
AutoReqProv: no
Requires: glibc >= 2.35, gtk3, glib2, libstdc++, libgcc, xz-libs, openssl-libs, polkit, iproute, iptables, shadow-utils, util-linux, bash, ca-certificates

%description
LaLune desktop VPN client including the Flutter UI, backend and protocol cores.

%install
mkdir -p %{buildroot}
cp -a "$root/." %{buildroot}/

%files
%defattr(-,root,root,-)
/usr/bin/lalune
/usr/lib/lalune
/usr/share/applications/lalune.desktop
/usr/share/pixmaps/lalune.png
/usr/share/doc/lalune
SPEC
rpmbuild -bb --define "_topdir $rpm_top" --target "$rpm_arch" "$rpm_top/SPECS/lalune.spec"
rpm="$PWD/Output/LaLune-linux-$rpm_arch.rpm"
built="$(find "$rpm_top/RPMS" -name 'lalune-*.rpm' -type f -print -quit)"
test -n "$built"
cp "$built" "$rpm"
# Validate actual package metadata and contents, then exercise the first-launch
# installer offline with a fresh HOME for both package types.
test "$(dpkg-deb -f "$deb" Architecture)" = "$PACKAGE_ARCH"
test "$(rpm -qp --qf '%{ARCH}' "$rpm")" = "$rpm_arch"
mkdir "$tmp/deb-extracted" "$tmp/rpm-extracted"
dpkg-deb -x "$deb" "$tmp/deb-extracted"
(cd "$tmp/rpm-extracted"; rpm2cpio "$rpm" | cpio -idm --quiet)
for extracted in "$tmp/deb-extracted" "$tmp/rpm-extracted"; do
    diff -qr "$root/usr" "$extracted/usr"
    home="$(mktemp -d "$tmp/home.XXXXXX")"
    HOME="$home" "$extracted/usr/bin/lalune" --prepare-only
    for core in csqtt-core csqtt-219 csqttr-core rovs-core tots-client lalune-jorey lalune-soar; do
        test -x "$home/.la-lune/$core"
        source="$prefix/cores/$core"
        cmp "$source" "$home/.la-lune/$core"
    done
    printf 'preserve me\n' > "$home/.la-lune/settings.json"
    HOME="$home" "$extracted/usr/bin/lalune" --prepare-only
    grep -Fx 'preserve me' "$home/.la-lune/settings.json"
done
ls -lh "$deb" "$rpm"
