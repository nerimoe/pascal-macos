#!/bin/bash
# Builds the Metal plugin and translator from NullMoth v3.2 plus userland/nullmoth/*.patch. Installs nothing.
#   build-nullmoth-3.2.sh NEW_DIR
# Needs network access, Xcode or the Command Line Tools, and stable Rust with the x86_64-apple-darwin target.
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd); O=${1:?usage: build-nullmoth-3.2.sh NEW_DIR}
[ ! -e "$O" ] || { echo "$O exists" >&2; exit 1; }
git clone -q --depth 1 -b v3.2 https://github.com/nullmoth/nvidia-macos-driver.git "$O"; O=$(cd "$O" && pwd)
[ "$(git -C "$O" rev-parse HEAD)" = f9e3dd03c05ad4c8d42bf33bed1134653d3529b2 ] || { echo "v3.2 is not the expected commit" >&2; exit 1; }
git clone -q --depth 1 -b v1.4.367 https://github.com/KhronosGroup/Vulkan-Headers.git "$O/vulkan-headers"
for p in "$R"/userland/nullmoth/0*.patch; do git -C "$O" apply "$p"; done
(cd "$O/translator/wrapper" && MACOSX_DEPLOYMENT_TARGET=15.0 RUSTUP_TOOLCHAIN=${RUSTUP_TOOLCHAIN:-stable} \
  cargo build --release --locked --target x86_64-apple-darwin --target-dir "$O/target")
cp "$O/target/x86_64-apple-darwin/release/libnvmtl_translate.dylib" "$O/"
(cd "$O/plugin" && xcrun clang -arch x86_64 -mmacosx-version-min=15.0 -bundle -fobjc-arc -O1 -DNVMTL_RELEASE=1 \
  -Wno-protocol -Wno-incomplete-implementation -I"$O/vulkan-headers/include" -o "$O/NVMTLDriver" \
  NVMTLDevice.m nvmtl_dlss.c dlss/elfhost.c dlss/lnxlibc.c -framework Foundation -framework Metal -framework IOSurface \
  -framework MetalFX -framework IOKit -framework QuartzCore -framework CoreGraphics -liconv 2>"$O/plugin-build.txt") \
  || { grep -A3 "error:" "$O/plugin-build.txt" >&2; exit 1; }
echo "built: $O/NVMTLDriver $O/libnvmtl_translate.dylib"
