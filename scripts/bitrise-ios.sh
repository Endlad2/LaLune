#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build the unsigned iOS IPA on a Bitrise macOS runner. Mirrors the Apple
# steps from .github/workflows/build.yml without depending on GitHub-hosted
# macOS runners.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"

FLUTTER_VERSION=${FLUTTER_VERSION:-3.47.5}
export LALUNE_RELEASE_TAG=${LALUNE_RELEASE_TAG:-}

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
    rustup target add aarch64-apple-ios
}

ensure_xcodegen() {
    if ! command -v xcodegen >/dev/null 2>&1; then
        brew install xcodegen
    fi
}

fetch_repo() {
    local dir=$1 url=$2 ref=$3
    if [[ ! -d "$dir/.git" ]]; then
        mkdir -p "$(dirname "$dir")"
        git clone --no-checkout "$url" "$dir"
    fi
    if ! git -C "$dir" fetch --depth 1 origin "$ref"; then
        git -C "$dir" fetch origin
    fi
    git -C "$dir" checkout --force "$ref"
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
ensure_xcodegen

mkdir -p ios-core-source ios-prebuilt
fetch_repo ios-core-source/csqtt219 https://github.com/Endlad2/csqtt-core.git \
    eda00fce6343430b40413da01791946dccb9c6ff
fetch_repo ios-core-source/jorey https://github.com/Endlad2/Jorey.git \
    669a2a06e6ab46ba4edd5e01ca63ca5fb659be75
fetch_repo ios-core-source/tots https://github.com/Endlad2/ToTS.git \
    4a168f938958ff47f33c9eb34b567adc500f64d1

python3 scripts/fetch-core-asset.py csqtt-core libcsqtt_ios_core.a \
    ios-prebuilt/libcsqtt_ios_core.a
python3 scripts/fetch-core-asset.py csqttr-core libcsqttr_ios_core.a \
    ios-prebuilt/libcsqttr_ios_core.a
python3 scripts/fetch-core-asset.py RoVS librovs_ios_core.a \
    ios-prebuilt/librovs_ios_core.a

bash scripts/build-ios-cores.sh ios-core-source ios-prebuilt
bash scripts/build-soar-ios.sh
bash scripts/build-tots-ios.sh ios-core-source/tots

sh Frontend/ios/sync-backend.sh
for required in TunnelSession.swift LaLuneCoreBridge.h; do
    test -f "Frontend/ios/Runner/$required"
done
test -f Frontend/ios/Tunnel/PacketTunnelProvider.swift

rm -rf Frontend/assets
cp -R Assets Frontend/assets

(
    cd Frontend
    flutter pub get
    flutter build ios-framework --output=ios/Flutter --no-debug --no-profile \
        --release "--dart-define=LALUNE_RELEASE_TAG=$LALUNE_RELEASE_TAG" --no-codesign
)

(
    cd Frontend/ios
    test -f Podfile
    python3 ../../scripts/prepare-ios-frameworks.py .
    xcodegen generate --spec project.generated.yml
    PBX=Runner.xcodeproj/project.pbxproj
    if grep -q 'objectVersion = 77;' "$PBX"; then
        sed -i '' 's/objectVersion = 77;/objectVersion = 56;/g' "$PBX"
    fi
    grep -q 'TunnelSession.swift' "$PBX"
    grep -q 'PacketTunnelProvider.swift' "$PBX"
    grep -q 'LaLuneTunnel.appex' "$PBX"

    COMMON=(
        -project Runner.xcodeproj
        -scheme Runner
        -configuration Release
        -derivedDataPath build/DerivedData
        SUPPORTED_PLATFORMS=iphoneos
        SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD=NO
        SUPPORTS_MACCATALYST=NO
        ARCHS=arm64
        ONLY_ACTIVE_ARCH=NO
        CURRENT_PROJECT_VERSION="${BITRISE_BUILD_NUMBER:-1}"
        CODE_SIGNING_ALLOWED=NO
        CODE_SIGNING_REQUIRED=NO
        CODE_SIGN_IDENTITY=""
        DEVELOPMENT_TEAM=""
    )
    xcodebuild build "${COMMON[@]}" -sdk iphoneos \
        -destination 'generic/platform=iOS' \
        > xcodebuild-bitrise.log 2>&1 || {
            tail -120 xcodebuild-bitrise.log
            exit 1
        }
    APP=build/DerivedData/Build/Products/Release-iphoneos/LaLune.app
    test -d "$APP"
    rm -rf build/Payload build/LaLune.ipa
    mkdir -p build/Payload
    cp -R "$APP" build/Payload/LaLune.app
    (cd build && zip -qry LaLune.ipa Payload)
    ls -la build/LaLune.ipa
)

deploy=${BITRISE_DEPLOY_DIR:-"$root/bitrise-deploy"}
mkdir -p "$deploy"
# The Bitrise deploy step tries to parse a bare .ipa as a signed app and
# rejects an unsigned one (no embedded.mobileprovision). A zip containing the
# IPA is uploaded as a generic artifact instead.
rm -f "$deploy/LaLune-iOS-unsigned.ipa"
(cd Frontend/ios/build && zip -qry LaLune-iOS-unsigned.zip LaLune.ipa)
cp Frontend/ios/build/LaLune-iOS-unsigned.zip "$deploy/LaLune-iOS-unsigned.zip"
echo "iOS IPA zip: $deploy/LaLune-iOS-unsigned.zip"
