#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

ndk=$(cd -- "${1:?Android NDK path required}" && pwd)
output=${2:?jniLibs output path required}
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
crate="$root/Core/lalune-dns"
toolchain="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin"

for target in aarch64-linux-android armv7-linux-androideabi x86_64-linux-android; do
    case "$target" in
        aarch64-linux-android) abi=arm64-v8a; clang=aarch64-linux-android24-clang ;;
        armv7-linux-androideabi) abi=armeabi-v7a; clang=armv7a-linux-androideabi24-clang ;;
        x86_64-linux-android) abi=x86_64; clang=x86_64-linux-android24-clang ;;
    esac
    tool_target=${target//-/_}
    compiler="$toolchain/$clang"
    test -x "$compiler"
    builtins=$("$compiler" --print-libgcc-file-name)
    test -f "$builtins"
    rustup target add "$target"
    env "CARGO_TARGET_${tool_target^^}_LINKER=$compiler" \
        "CC_${tool_target}=$compiler" \
        "AR_${tool_target}=$toolchain/llvm-ar" \
        CARGO_TARGET_DIR="$crate/target" \
        cargo rustc --locked --release --target "$target" --manifest-path "$crate/Cargo.toml" \
        --lib --crate-type cdylib -- -C "link-arg=$builtins" -C "link-arg=-Wl,-z,max-page-size=16384"
    library="$crate/target/$target/release/liblalune_dns.so"
    "$toolchain/llvm-readelf" --file-header "$library"
    symbols=$("$toolchain/llvm-nm" --defined-only --dynamic "$library")
    grep -Eq ' T Java_com_lalune_lalune_LaluneDns_nativeStart$' <<<"$symbols"
    grep -Eq ' T Java_com_lalune_lalune_LaluneDns_nativeStop$' <<<"$symbols"
    install -D -m 644 "$library" "$output/$abi/liblalune_dns.so"
done
