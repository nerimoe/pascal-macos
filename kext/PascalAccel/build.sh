#!/bin/bash
# Build PascalAccel.kext on Intel macOS (CLT only) and optionally link-check it into a scratch Auxiliary KC.
#   build.sh                 -> $OUT/PascalAccel.kext            (OUT defaults to ~/pascal-accel/build)
#   NM_TAHOE=1 build.sh      -> the macOS 26 build
#   build.sh linkcheck       -> also kmutil create a scratch aux KC against the running Boot+System KCs (sudo)
# Needs NullMoth's reconstructed IOAcceleratorFamily2 headers (kexts/NVRM/accel/{iofam,re}); point NMACCEL at a copy.
#   cp -R nullmoth/kexts/NVRM/accel/{iofam,re} nullmoth/{LICENSE,NOTICE} ~/pascal-accel/nullmoth-accel/
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NMACCEL=${NMACCEL:-$HOME/pascal-accel/nullmoth-accel}
OUT=${OUT:-$HOME/pascal-accel/build}
VERSION=${VERSION:-0.1.0}
SDK=$(xcrun --sdk macosx --show-sdk-path)
KHDR="$SDK/System/Library/Frameworks/Kernel.framework/Headers"
[ -f "$NMACCEL/re/IOGraphicsAccelerator2.h" ] && [ -f "$NMACCEL/iofam/IOAccelTask.h" ] || { echo "NullMoth accel headers missing in $NMACCEL" >&2; exit 1; }
mkdir -p "$OUT"
B="$OUT/PascalAccel.kext"

CFLAGS=( -arch x86_64 -mmacosx-version-min=15.0 -isysroot "$SDK" -fapple-kext -mkernel -nostdinc -I"$KHDR"
  -I"$NMACCEL/re" -I"$NMACCEL/iofam"
  -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT ${NM_TAHOE:+-DNM_TAHOE}
  -std=c++17 -fno-rtti -fno-exceptions -fno-builtin -fno-common
  -Wall -Wno-unused-parameter -Wno-inconsistent-missing-override -Wno-unused-function -Wno-unused-private-field -Wno-deprecated-declarations -O2 -g )
xcrun clang++ "${CFLAGS[@]}" -c "$HERE/PascalAccel.cpp" -o "$OUT/PascalAccel.o" 2>"$OUT/compile.log" \
  || { grep -E "error|warning" "$OUT/compile.log" | head -40; exit 1; }
grep -c warning "$OUT/compile.log" | sed 's/^/compile warnings: /' || true
xcrun clang++ -arch x86_64 -mmacosx-version-min=15.0 -isysroot "$SDK" -fapple-kext -mkernel -nostdlib \
  -Xlinker -kext -o "$OUT/PascalAccel" "$OUT/PascalAccel.o" -lkmodc++ -lkmod -lcc_kext 2>"$OUT/link.log" \
  || { head -40 "$OUT/link.log"; exit 1; }
rm -rf "$B"; mkdir -p "$B/Contents/MacOS"
cp "$OUT/PascalAccel" "$B/Contents/MacOS/PascalAccel"
sed "s/@VERSION@/$VERSION/" "$HERE/Info.plist" > "$B/Contents/Info.plist"
plutil -lint "$B/Contents/Info.plist" >/dev/null
codesign --force --sign - "$B" 2>/dev/null || true
nm -u "$OUT/PascalAccel" | sort > "$OUT/undefined.txt"
echo "PascalAccel.kext: $(stat -f %z "$B/Contents/MacOS/PascalAccel") B, $(wc -l < "$OUT/undefined.txt" | tr -d ' ') undefined symbols, md5 $(md5 -q "$B/Contents/MacOS/PascalAccel")"

if [ "${1:-}" = linkcheck ]; then
  # kmutil on macOS 26 links a kext with unexported symbols without an error; such a kext panics at boot.
  /usr/bin/python3 "$HERE/kc_missing.py" "$B/Contents/MacOS/PascalAccel" || { echo "linkcheck FAILED: symbols above are not exported (macOS 26 needs NM_TAHOE=1)"; exit 1; }
  T=/tmp/kc-PascalAccel; sudo rm -rf "$T"; mkdir -p "$T/repo"
  cp -R "$B" "$T/repo/"
  sudo chown -R root:wheel "$T/repo"
  sudo kmutil create -n aux --allow-missing-kdk -a x86_64 --volume-root / \
    -B /System/Library/KernelCollections/BootKernelExtensions.kc \
    -S /System/Library/KernelCollections/SystemKernelExtensions.kc \
    --repository "$T/repo" -p "$T/repo/PascalAccel.kext" -A "$T/aux.kc" 2>&1 | tee "$OUT/linkcheck.log"
  [ -s "$T/aux.kc" ] || { echo "linkcheck FAILED (no aux.kc)"; exit 1; }
  kmutil inspect -a x86_64 -A "$T/aux.kc" 2>/dev/null | grep -i pascal | tee -a "$OUT/linkcheck.log"
  echo "linkcheck OK: PascalAccel links against this system's Boot+System KCs ($(stat -f %z "$T/aux.kc") B aux.kc)"
fi
