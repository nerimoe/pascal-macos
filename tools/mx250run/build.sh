#!/bin/bash
# build.sh [DIR]: build the MX250 launcher and the side-by-side demo into DIR (default ~/Applications/MX250)
set -euo pipefail
cd "$(dirname "$0")"; out=${1:-$HOME/Applications/MX250}; mkdir -p "$out"
f="-arch x86_64 -mmacosx-version-min=14.0 -fobjc-arc -O2 -framework Cocoa -framework Metal -framework QuartzCore -framework IOSurface"
clang $f -dynamiclib mx250.m -install_name @rpath/mx250.dylib -o "$out/mx250.dylib"
install -m 755 mx250run "$out/"
osacompile -o "$out/用 MX250 打开.app" launcher.applescript
app="$out/核显对比 MX250.app"; mkdir -p "$app/Contents/MacOS"
clang $f compare.m -o "$app/Contents/MacOS/GPUCompare"
plutil -create xml1 "$app/Contents/Info.plist"
for kv in CFBundleExecutable=GPUCompare CFBundleIdentifier=moe.neri.GPUCompare CFBundleName=GPUCompare CFBundlePackageType=APPL; do
  plutil -insert "${kv%%=*}" -string "${kv#*=}" "$app/Contents/Info.plist"
done
codesign -fs - "$out/mx250.dylib" "$app"
