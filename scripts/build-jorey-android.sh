#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

ndk=$(cd -- "$1" && pwd)
output=$2
shift 2
# LuaJIT passes the compiler path through make. Use a short path even when
# the SDK is installed under a directory with spaces.
scratch=$(mktemp -d)
trap 'unlink "$scratch/ndk"; rmdir "$scratch"' EXIT
ln -s "$ndk" "$scratch/ndk"
toolchain="$scratch/ndk/toolchains/llvm/prebuilt/linux-x86_64/bin"
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
if (($# == 0)); then
    set -- aarch64-linux-android armv7-linux-androideabi x86_64-linux-android
fi

for target in "$@"; do
    case "$target" in
        aarch64-linux-android) abi=arm64-v8a; clang=aarch64-linux-android24-clang ;;
        armv7-linux-androideabi) abi=armeabi-v7a; clang=armv7a-linux-androideabi24-clang ;;
        x86_64-linux-android) abi=x86_64; clang=x86_64-linux-android24-clang ;;
        *) printf 'Unsupported Android target: %s\n' "$target" >&2; exit 1 ;;
    esac
    tool_target=${target//-/_}
    compiler="$toolchain/$clang"
    builtins=$("$compiler" --print-libgcc-file-name)
    test -f "$builtins"
    rustup target add "$target"
    env "CARGO_TARGET_${tool_target^^}_LINKER=$compiler" \
        "CC_${tool_target}=$toolchain/$clang" \
        "AR_${tool_target}=$toolchain/llvm-ar" \
        CARGO_TARGET_DIR="$root/Core/Jorey/target" \
        cargo rustc --manifest-path "$root/Core/Jorey/Cargo.toml" --locked --release --target "$target" \
        -- -C "link-arg=$builtins" -C "link-arg=-Wl,-z,max-page-size=16384"
    binary="$root/Core/Jorey/target/$target/release/lalune-jorey"
    install -D -m 755 "$binary" "$output/$abi/libjorey.so"
done
