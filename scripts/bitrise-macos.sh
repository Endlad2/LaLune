#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build the universal macOS app and DMG on a Bitrise macOS runner.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"

FLUTTER_VERSION=${FLUTTER_VERSION:-3.47.5}

ensure_flutter() {
    if ! command -v flutter >/dev/null 2>&1; then
        export PATH="$HOME/flutter/bin:$PATH"
    fi
    if ! command -v flutter >/dev/null 2>&1; then
        git clone --depth 1 --branch "$FLUTTER_VERSION" \
            https://github.com/flutter/flutter.git "$HOME/flutter"
        export PATH="$HOME/flutter/bin:$PATH"
    fi
    flutter --version
}

ensure_rust() {
    if ! command -v cargo >/dev/null 2>&1; then
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
        export PATH="$HOME/.cargo/bin:$PATH"
    fi
    rustup target add aarch64-apple-darwin x86_64-apple-darwin
}

ensure_go() {
    if ! command -v go >/dev/null 2>&1; then
        brew install go
    fi
    go version
}

source .github/scripts/release_version.sh
if [[ -n "${BITRISE_GIT_TAG:-}" ]]; then
    VERSION=$BITRISE_GIT_TAG
else
    VERSION="$(stable_base 2>/dev/null || echo 1.1.6)-$(git rev-parse --short=7 HEAD)"
fi
package_version=${VERSION#v}
FILE_VERSION=$(file_version "$VERSION")
export LALUNE_RELEASE_TAG=$VERSION
python3 .github/scripts/stamp_version.py "$FILE_VERSION"

ensure_flutter
ensure_rust
ensure_go

for target in x86_64-apple-darwin aarch64-apple-darwin; do
    cargo build --release --manifest-path Backend/Desktop/Cargo.toml --target "$target"
done
mkdir -p dist-macos
lipo -create -output dist-macos/lalune-backend \
    Backend/Desktop/target/x86_64-apple-darwin/release/lalune-backend \
    Backend/Desktop/target/aarch64-apple-darwin/release/lalune-backend

(
    cd Core/WbChatLogin
    mkdir -p ../../dist-macos
    for arch in amd64 arm64; do
        GOOS=darwin GOARCH="$arch" CGO_ENABLED=0 go build -trimpath \
            -ldflags "-s -w" -o "../../dist-macos/wb-chat-login-$arch" .
    done
)
lipo -create -output dist-macos/lalune-wb-chat-login \
    dist-macos/wb-chat-login-amd64 dist-macos/wb-chat-login-arm64

for target in x86_64-apple-darwin aarch64-apple-darwin; do
    cargo build --locked --release --manifest-path Core/DeployManager/Cargo.toml \
        --target "$target"
done
lipo -create -output dist-macos/lalune-deploy-manager \
    Core/DeployManager/target/x86_64-apple-darwin/release/lalune-deploy-manager \
    Core/DeployManager/target/aarch64-apple-darwin/release/lalune-deploy-manager

rm -rf Frontend/assets
mkdir -p Frontend/assets
cp -R Assets/. Frontend/assets/
(
    cd Frontend
    flutter config --enable-macos-desktop
    flutter pub get
    flutter build macos --release --dart-define="LALUNE_RELEASE_TAG=$LALUNE_RELEASE_TAG"
)

mkdir -p dist-macos/cores Output dist-macos/tots-unpack
python3 scripts/fetch-core-asset.py csqtt-core client-macos-universal \
    dist-macos/cores/csqtt-core
python3 scripts/fetch-core-asset.py csqtt-219 client-macos-x86_64 \
    dist-macos/cores/csqtt-219
python3 scripts/fetch-core-asset.py csqttr-core client-macos-universal \
    dist-macos/cores/csqttr-core
python3 scripts/fetch-core-asset.py RoVS client-macos-universal \
    dist-macos/cores/rovs-core
python3 scripts/fetch-core-asset.py ToTS tots-client-universal-apple-darwin.tar.gz \
    dist-macos/cores/tots-client-aarch64-apple-darwin.tar.gz
tar -xzf dist-macos/cores/tots-client-aarch64-apple-darwin.tar.gz \
    -C dist-macos/tots-unpack
install -m 755 dist-macos/tots-unpack/tots-client dist-macos/cores/tots-client
for core in csqtt-core csqtt-219 csqttr-core rovs-core tots-client; do
    codesign --force --sign - "dist-macos/cores/$core"
    codesign --verify --strict "dist-macos/cores/$core"
done
python3 -c 'import json; print(json.load(open("Core/csqtt-core/release.json"))["tag"])' \
    > dist-macos/cores/LATEST.Csqtt
python3 -c 'import json; print(json.load(open("Core/csqtt-core/release-2.1.9.json"))["tag"])' \
    > dist-macos/cores/LATEST.CSQTT-2.1.9
python3 -c 'import json; print(json.load(open("Core/csqttr-core/release.json"))["tag"])' \
    > dist-macos/cores/LATEST.Csqttr
python3 -c 'import json; print(json.load(open("Core/RoVS/release.json"))["tag"])' \
    > dist-macos/cores/LATEST.RoVS
python3 -c 'import json; print(json.load(open("Core/ToTS/release.json"))["commit"])' \
    > dist-macos/cores/LATEST.ToTS

mkdir -p Output
for target in aarch64-apple-darwin x86_64-apple-darwin; do
    arch=${target%%-*}
    cargo build --locked --release --manifest-path Core/Jorey/Cargo.toml --target "$target"
    cargo build --locked --release --manifest-path Core/Soar/Cargo.toml \
        --bin lalune-soar --target "$target"
    install -m 755 "Core/Jorey/target/$target/release/lalune-jorey" "Output/lalune-jorey-macos-$arch"
    install -m 755 "Core/Soar/target/$target/release/lalune-soar" "Output/lalune-soar-macos-$arch"
    codesign --force --sign - "Output/lalune-jorey-macos-$arch"
    codesign --force --sign - "Output/lalune-soar-macos-$arch"
    codesign --verify --strict "Output/lalune-jorey-macos-$arch"
    codesign --verify --strict "Output/lalune-soar-macos-$arch"
done
lipo -create -output dist-macos/cores/lalune-soar \
    Core/Soar/target/aarch64-apple-darwin/release/lalune-soar \
    Core/Soar/target/x86_64-apple-darwin/release/lalune-soar
codesign --force --sign - dist-macos/cores/lalune-soar
awk -F '"' '/^version = "/ { print $2; exit }' Core/Soar/Cargo.toml \
    > dist-macos/cores/LATEST.Soar

mkdir -p dist-macos/dmg-root
APP=dist-macos/LaLune.app
ditto Frontend/build/macos/Build/Products/Release/lalune.app "$APP"
cp dist-macos/lalune-deploy-manager "$APP/Contents/Resources/lalune-deploy-manager"
cp dist-macos/lalune-backend "$APP/Contents/Resources/lalune-backend"
cp dist-macos/lalune-wb-chat-login "$APP/Contents/Resources/lalune-wb-chat-login"
for helper in lalune-backend lalune-deploy-manager lalune-wb-chat-login; do
    chmod 755 "$APP/Contents/Resources/$helper"
    codesign --force --sign - "$APP/Contents/Resources/$helper"
done
bash scripts/bundle-macos-cores.sh dist-macos/cores "$APP/Contents/Resources/cores"
(
    cd "$APP/Contents/Resources/cores"
    zip -q -X "$root/Output/MacOS-core.zip" ./*
)
unzip -t Output/MacOS-core.zip
cp dist-macos/cores/tots-client-aarch64-apple-darwin.tar.gz Output/
codesign --force --deep --preserve-metadata=entitlements --sign - "$APP"
codesign --verify --deep --strict "$APP"
ditto -c -k --keepParent "$APP" Output/LaLune-macOS.zip
ditto "$APP" dist-macos/dmg-root/LaLune.app
ln -s /Applications dist-macos/dmg-root/Applications
hdiutil create -volname LaLune -srcfolder dist-macos/dmg-root -ov \
    -format UDZO Output/LaLune-macOS.dmg
cp dist-macos/lalune-backend Output/lalune-backend-macos

deploy=${BITRISE_DEPLOY_DIR:-"$root/bitrise-deploy"}
mkdir -p "$deploy"
cp Output/* "$deploy/"
echo "macOS artifacts: $deploy"
