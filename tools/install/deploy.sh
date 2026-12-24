#!/bin/bash
# deploy.sh -- put PascalAccel + NullMoth's Metal plugin (on our NVK) onto the Mac that has the MX250. Run there as root.
# Run the steps in order, rebooting where it says so. docs/build.md has the whole procedure.
#
#   sudo ./deploy.sh check       read-only preflight: inputs present, SIP state, boot-args, scratch aux-KC link test
#   sudo ./deploy.sh opencore    edit the OpenCore config.plist named by OC_CFG=... (SIP bits, boot-args, NVRAM Delete); then REBOOT
#   sudo ./deploy.sh install     (SIP filesystem protection must be off) copy GPU bundles + kext, build and publish the
#                                Auxiliary KC from /Library/Extensions; then REBOOT
#   sudo ./deploy.sh verify      after the reboot: kext loaded, IORegistry properties, sysctls, Metal device list
#   sudo ./deploy.sh uninstall   remove everything `install` added and rebuild the Aux KC; then REBOOT
#   sudo ./deploy.sh kext        replace only PascalAccel.kext and rebuild the Aux KC; then REBOOT
#
# Inputs (override with env vars; defaults are the usual build locations):
#   KEXT     PascalAccel.kext                (~/pascal-accel/build, from kext/PascalAccel/build.sh)
#   PLUGIN   NVMTLDriver Mach-O bundle exe    (tools/repro/build-nullmoth-3.2.sh; falls back to the package binary)
#   XLATE    libnvmtl_translate.dylib         (same build; falls back to the package)
#   NVK      libvulkan_nouveau.dylib built with nvkmd/pascal (REQUIRED; ALLOW_NO_NVK=1 installs without it: Metal
#            then gets the device object but NVMTLDevice refuses it, "NVK did not come up")
#   PKG      unpacked NullMoth package        (~/nullmoth-pkg/x/pkgroot; 3.2, or 2.0.2): Vulkan loader, AIR reader,
#            the bundle's Info.plist
#   AMFI=1   also add amfi_get_out_of_my_way=0x1 amfi=0x80 ipc_control_port_options=0 (see `opencore` below)
#
# Licences: NVMTLDriver/libnvmtl_translate/NVK patch and NVAccel-derived PascalAccel are NullMoth code under
# PolyForm-Noncommercial-1.0.0 (translator: LGPL-3.0-or-later); this is a private noncommercial research install.
# The NullMoth LICENSE/NOTICE are copied next to the bundle (/Library/GPUBundles/nvmtl/NULLMOTH-LICENSE, -NOTICE).
set -uo pipefail
U=${SUDO_USER:?run this with sudo from your own account}; H=$(eval echo "~$U")
PKG=${PKG:-$H/nullmoth-pkg/x/pkgroot}
NMSRC=${NMSRC:-$H/src/nullmoth-src}
KEXT=${KEXT:-$H/pascal-accel/build/PascalAccel.kext}
PLUGIN=${PLUGIN:-$NMSRC/plugin/out/NVMTLDriver}
XLATE=${XLATE:-$NMSRC/translator/target/release/libnvmtl_translate.dylib}
NVK=${NVK:-$H/src/mesa-build-pascal/src/nouveau/vulkan/libvulkan_nouveau.dylib}
NMLIC=${NMLIC:-$H/pascal-accel/nullmoth-accel}   # NullMoth LICENSE + NOTICE (synced with the headers, see build.sh)
PKG_BUNDLE=$PKG/Library/GPUBundles/NVMTLDriver.bundle
PKG_NVMTL=$PKG/Library/GPUBundles/nvmtl
GB=/Library/GPUBundles; EXT=/Library/Extensions; KC=/Library/KernelCollections/AuxiliaryKernelExtensions.kc
KB=/System/Library/KernelCollections/BootKernelExtensions.kc; KS=/System/Library/KernelCollections/SystemKernelExtensions.kc
NVG=7C436110-AB2A-4BBB-A880-FE41995C9F82
# 0x0A03 = UNTRUSTED_KEXTS 0x1 | UNRESTRICTED_FS 0x2 | UNAPPROVED_KEXTS 0x200 | UNAUTHENTICATED_ROOT 0x800
CSR=${CSR:-0x0A03}
# Every kext the Aux KC must keep: Apple ships AppleMobileDevice and others outside /Library/Extensions.
REPOS=(--repository "$EXT"); [ -d /Library/Apple/System/Library/Extensions ] && REPOS+=(--repository /Library/Apple/System/Library/Extensions)
BOOTARGS_ADD="pascalaccel=1"
[ "${AMFI:-0}" = 1 ] && BOOTARGS_ADD="$BOOTARGS_ADD amfi_get_out_of_my_way=0x1 amfi=0x80 ipc_control_port_options=0"

die() { echo "STOP: $*" >&2; exit 1; }
ok() { echo "  ok   $*"; }
note() { echo "  note $*"; }
[ "$(id -u)" = 0 ] || die "run with sudo"
pick() { [ -e "$1" ] && echo "$1" || echo "$2"; }
PLUGIN_SRC=$(pick "$PLUGIN" "$PKG_BUNDLE/Contents/MacOS/NVMTLDriver")
XLATE_SRC=$(pick "$XLATE" "$PKG_BUNDLE/Contents/MacOS/libnvmtl_translate.dylib")
sip_fs_off() { csrutil status 2>/dev/null | grep -E 'Filesystem Protections: disabled|status: disabled' >/dev/null; }

# kmutil on macOS 26 links a kext whose symbols are not exported without an error, and it panics at boot: check first.
exported() { /usr/bin/python3 "$(dirname "$0")/../../kext/PascalAccel/kc_missing.py" "$KEXT/Contents/MacOS/PascalAccel" || die "$KEXT uses symbols this macOS does not export (macOS 26: build with NM_TAHOE=1)"; }

inputs() {
  local bad=0 f
  for f in "$KEXT/Contents/MacOS/PascalAccel" "$PLUGIN_SRC" "$XLATE_SRC" "$PKG_BUNDLE/Contents/Info.plist" \
           "$PKG_BUNDLE/Contents/MacOS/air-runtime/libLLVM.dylib" "$PKG_BUNDLE/Contents/MacOS/air-runtime/libzstd.1.dylib" \
           "$PKG_NVMTL/libvulkan.1.4.362.dylib" "$NMLIC/LICENSE" "$NMLIC/NOTICE"; do
    if [ -e "$f" ]; then ok "$f"; else echo "  MISSING $f"; bad=1; fi
  done
  if [ -e "$NVK" ]; then ok "NVK $NVK"
    otool -L "$NVK" | grep -E '@rpath|/mamba/|/opt/' && note "NVK links non-system dylibs (see macos-userland.md 2.5) -- rebuild two-stage"
  elif [ "${ALLOW_NO_NVK:-0}" = 1 ]; then note "NVK missing ($NVK) -- installing without it (ALLOW_NO_NVK=1)"
  else echo "  MISSING NVK $NVK (set NVK=... or ALLOW_NO_NVK=1)"; bad=1; fi
  [ "$PLUGIN_SRC" = "$PLUGIN" ] || note "plugin: using the package binary (no build at $PLUGIN)"
  [ "$XLATE_SRC" = "$XLATE" ] || note "translator: using the package binary (no build at $XLATE)"
  return $bad
}

cmd_check() {
  echo "== inputs"; inputs || echo "  (missing inputs: install would stop)"
  echo "== system"
  sw_vers -productVersion | grep -E '^(15|26)\.' >/dev/null && ok "macOS $(sw_vers -productVersion) $(sw_vers -buildVersion)" || note "not macOS 15 or 26: PascalAccel's offsets are not checked here"
  csrutil status | sed 's/^/  /'
  echo "  csr-active-config: $(nvram csr-active-config 2>/dev/null | cut -f2-)   boot-args: $(nvram boot-args 2>/dev/null | cut -f2-)"
  sip_fs_off && ok "SIP filesystem protection off: install can write $GB and $KC" || note "SIP filesystem protection ON: run 'opencore', reboot, then 'install'"
  ioreg -r -c IOPCIDevice -d 1 -l -w0 | grep '"device-id" = <131d0000>' >/dev/null && ok "10de:1d13 on PCI" || note "no 10de:1d13 visible"
  ioreg -r -c PascalGPU -d 1 -w0 | grep "class PascalGPU" >/dev/null && ok "PascalGPU is running" || note "PascalGPU not running: PascalAccel will withhold MetalPluginName"
  echo "== scratch aux KC link test (nothing installed)"
  local T; T=$(mktemp -d /var/tmp/pascalaccel.XXXX); mkdir -p "$T/repo"
  for x in "$EXT"/*.kext; do [ -d "$x" ] && [ "$(basename "$x")" != PascalAccel.kext ] && cp -R "$x" "$T/repo/"; done
  cp -R "$KEXT" "$T/repo/" && chown -R root:wheel "$T/repo" && chmod -R go-w "$T/repo"
  if kmutil create -n aux --allow-missing-kdk -a x86_64 --volume-root / -B $KB -S $KS --repository "$T/repo" -A "$T/aux.kc" >"$T/kmutil.log" 2>&1 \
     && kmutil inspect -a x86_64 -A "$T/aux.kc" 2>/dev/null | grep dev.pascalmetal.PascalAccel >/dev/null; then ok "aux KC with PascalAccel links ($T/aux.kc)"
  else tail -20 "$T/kmutil.log"; echo "  FAILED: kmutil could not link PascalAccel"; fi
}

cmd_opencore() {
  # Why each setting (NullMoth README.md:50-53/98-116, docs/HOW-IT-WORKS.md:78-80, app/Resources/nullmoth-setup.sh:4-6):
  #  csr-active-config 0x0A03: 0x1+0x200 let an unsigned, unapproved third-party kext load from the Aux KC without the
  #    System Settings approval round-trip; 0x2 lets root write /Library/GPUBundles and /Library/KernelCollections
  #    (both rootless class KernelExtensionManagement, /System/Library/Sandbox/rootless.conf:7-8), and Metal only loads
  #    a GPU bundle that gpu_bundle_find_trusted() accepts: rootless_check_trusted_class(path,"KernelExtensionManagement")
  #    or a dyld-cache path (libsystem_sandbox) -- with FS protection on, an ad-hoc NVMTLDriver copied there is not
  #    "trusted"; 0x800 is part of NullMoth's tested value, kept for parity.
  #  SecureBootModel=Disabled: Apple Secure Boot refuses kexts Apple did not sign.
  #  pascalaccel=1: PascalAccel::start() refuses to run without it (boot-loop guard, like NullMoth's nvaccel=1).
  #  AMFI=1 adds amfi_get_out_of_my_way=0x1 amfi=0x80: NullMoth needs them so WindowServer (a platform binary with
  #    library validation) can load the ad-hoc-signed bundle; the same applies to any hardened-runtime/platform client.
  #    Our headless compute tools are ad-hoc and not hardened, so they are optional here. ipc_control_port_options=0
  #    only goes with them (hardened apps such as Firefox crash on their task control port when AMFI is relaxed).
  local CFG cur new k PB=/usr/libexec/PlistBuddy BA=":NVRAM:Add:$NVG:boot-args"
  CFG=${OC_CFG:-}; [ -f "$CFG" ] || die "mount the EFI partition and set OC_CFG=/path/to/EFI/OC/config.plist"
  cp "$CFG" "$CFG.pascalaccel-$(date +%Y%m%d-%H%M%S)"
  # csr-active-config (4-byte data, little-endian)
  local hex; hex=$(printf '%08x' $((CSR))); hex="${hex:6:2}${hex:4:2}${hex:2:2}${hex:0:2}"
  $PB -c "Delete :NVRAM:Add:$NVG:csr-active-config" "$CFG" 2>/dev/null
  plutil -insert "NVRAM.Add.$NVG.csr-active-config" -data "$(echo "$hex" | xxd -r -p | base64)" "$CFG" || die "csr-active-config"
  # OpenCore overwrites an existing NVRAM variable only if it is also listed under NVRAM > Delete
  $PB -c "Print :NVRAM:Delete:$NVG" "$CFG" >/dev/null 2>&1 || $PB -c "Add :NVRAM:Delete:$NVG array" "$CFG"
  for k in csr-active-config boot-args; do
    $PB -c "Print :NVRAM:Delete:$NVG" "$CFG" | grep -E "^ *$k\$" >/dev/null || plutil -insert "NVRAM.Delete.$NVG" -string "$k" -append "$CFG" || die "NVRAM Delete $k"
  done
  [ "$($PB -c 'Print :Misc:Security:SecureBootModel' "$CFG")" = Disabled ] || $PB -c "Set :Misc:Security:SecureBootModel Disabled" "$CFG"
  cur=$($PB -c "Print $BA" "$CFG" 2>/dev/null); new=$cur
  for a in $BOOTARGS_ADD; do case " $new " in *" ${a%%=*}="*|*" $a "*) ;; *) new="$new $a";; esac; done
  new=$(echo "$new" | sed 's/^ *//')
  $PB -c "Set $BA $new" "$CFG" 2>/dev/null || $PB -c "Add $BA string $new" "$CFG"
  plutil -lint "$CFG" >/dev/null || die "config.plist lint failed (backup next to it)"
  sync
  ok "OpenCore staged: csr-active-config $CSR, SecureBootModel Disabled, boot-args '$new'. REBOOT, then: sudo $0 install"
}

cmd_install() {
  sip_fs_off || die "SIP filesystem protection is on: run '$0 opencore' and reboot first"
  inputs || die "inputs missing (run '$0 check')"
  exported
  local BK; BK=/Library/PascalAccel/backup-$(date +%Y%m%d-%H%M%S); mkdir -p "$BK"
  for x in "$GB/NVMTLDriver.bundle" "$GB/nvmtl" "$GB/nvmtl-allow.txt" "$EXT/PascalAccel.kext" "$KC"; do [ -e "$x" ] && ditto "$x" "$BK/$(basename "$x")"; done
  ok "backup in $BK"
  # 1. the Metal plugin bundle: Info.plist from the package (BNDL com.nullmoth.NVMTLDriver), our exe, AIR->LLVM runtime
  local B=$GB/NVMTLDriver.bundle
  rm -rf "$B"; mkdir -p "$B/Contents/MacOS/air-runtime"
  cp "$PKG_BUNDLE/Contents/Info.plist" "$B/Contents/Info.plist"
  cp "$PLUGIN_SRC" "$B/Contents/MacOS/NVMTLDriver"
  cp "$XLATE_SRC" "$B/Contents/MacOS/libnvmtl_translate.dylib"
  # in-process AIR bitcode -> LLVM text (NVMTLLibraryLoad.m:490-552): Homebrew-style LLVM 21.1.8 libLLVM + libzstd
  cp "$PKG_BUNDLE/Contents/MacOS/air-runtime/libLLVM.dylib" "$PKG_BUNDLE/Contents/MacOS/air-runtime/libzstd.1.dylib" "$B/Contents/MacOS/air-runtime/"
  mkdir -p "$B/Contents/Resources" && ditto "$PKG_BUNDLE/Contents/Resources/air-runtime" "$B/Contents/Resources/air-runtime"   # LLVM/zstd licences
  # 2. nvmtl: Vulkan loader + our NVK + ICD json + translator (source plugin dlopens it from here) + air-opt fallback
  local N=$GB/nvmtl
  rm -rf "$N"; mkdir -p "$N/aircache" "$N/spvcache"
  cp "$PKG_NVMTL/libvulkan.1.4.362.dylib" "$N/"; ln -s libvulkan.1.4.362.dylib "$N/libvulkan.1.dylib"; ln -s libvulkan.1.dylib "$N/libvulkan.dylib"
  [ -e "$NVK" ] && cp "$NVK" "$N/libvulkan_nouveau.dylib"
  cat > "$N/nvk_icd.json" <<'EOF'
{
    "ICD": {
        "api_version": "1.3.0",
        "library_path": "/Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib"
    },
    "file_format_version": "1.0.0"
}
EOF
  cp "$XLATE_SRC" "$N/libnvmtl_translate.dylib"
  # Spawned only when the in-process AIR reader fails: 3.2 has nvmtl-air-dis beside the plugin, 2.0.2 had air-opt here.
  [ -e "$PKG_BUNDLE/Contents/MacOS/nvmtl-air-dis" ] && cp "$PKG_BUNDLE/Contents/MacOS/nvmtl-air-dis" "$B/Contents/MacOS/"
  [ -e "$PKG_NVMTL/air-opt" ] && cp "$PKG_NVMTL/air-opt" "$N/air-opt"
  # knobs read by NVMTLObjects.m:95-125 (environment still wins): keep the RTX-50/Turing-only lanes off on Pascal
  cat > "$N/nvrm610.conf" <<'EOF'
# GP108 (sm_61). Only NVMTL_/NVK_/NVRM_ keys are read.
NVMTL_DIRECT_SASS=0
NVMTL_VENDOR_COMPILER=0
NVMTL_NO_NVDEC=1
NVMTL_NO_NVDEC_HEVC=1
NVMTL_NO_NVENC=1
NVMTL_NO_NVENC_HEVC=1
# Set NVMTL_LOG_PATH in the application's environment when collecting diagnostics.
EOF
  for f in LICENSE NOTICE; do cp "$NMLIC/$f" "$N/NULLMOTH-$f"; cp "$NMLIC/$f" "$B/Contents/Resources/NULLMOTH-$f"; done
  # 3. allow-list (NVMTLDevice.m:315-349): every process ("*") except the two display-path ones. WindowServer is refused twice (debug.nvaccel_headless=1 and here).
  #    loginwindow also stays on the display path: its SceneKit avatar can synchronously compile on the login UI thread.
  printf '%s\n' '# Which processes get the MX250 as a Metal device: * = all, -name = never' \
                '-WindowServer' '-loginwindow' '*' > "$GB/nvmtl-allow.txt"
  chown -R root:wheel "$B" "$N" "$GB/nvmtl-allow.txt"; chmod -R go-w,a+rX "$B" "$N"; chmod 644 "$GB/nvmtl-allow.txt"
  chmod 0777 "$N/aircache" "$N/spvcache"    # one shader cache shared by all users (NullMoth: _windowserver 0755)
  for f in "$B/Contents/MacOS/NVMTLDriver" "$B/Contents/MacOS/libnvmtl_translate.dylib" "$B/Contents/MacOS/air-runtime/"*.dylib "$N"/*.dylib "$N/air-opt" "$B/Contents/MacOS/nvmtl-air-dis"; do
    [ -L "$f" ] || [ ! -e "$f" ] || codesign -f -s - "$f" 2>/dev/null; done
  codesign -f -s - "$B" 2>/dev/null
  ok "GPU bundles in $GB"
  # 4. the kext and the Auxiliary KC (IOAcceleratorFamily2/IOGraphicsFamily live in the System KC, so PascalAccel
  #    cannot be injected by OpenCore; it must be in the Aux KC, built against the on-disk Boot+System KCs)
  rm -rf "$EXT/PascalAccel.kext"; ditto "$KEXT" "$EXT/PascalAccel.kext"
  chown -R root:wheel "$EXT/PascalAccel.kext"; chmod -R 755 "$EXT/PascalAccel.kext"
  local NEW=$KC.pascalaccel-new; rm -f "$NEW"
  kmutil create -n aux --allow-missing-kdk -a x86_64 --volume-root / -B $KB -S $KS "${REPOS[@]}" -A "$NEW" -z \
    >/var/tmp/pascalaccel-kmutil.log 2>&1 || { tail -20 /var/tmp/pascalaccel-kmutil.log; die "aux KC build failed (backup $BK)"; }
  kmutil inspect -a x86_64 -A "$NEW" 2>/dev/null | grep dev.pascalmetal.PascalAccel >/dev/null || die "PascalAccel missing from the new aux KC"
  mv -f "$NEW" "$KC" || die "cannot publish $KC"
  ok "aux KC published ($KC): $(kmutil inspect -a x86_64 -A "$KC" 2>/dev/null | grep -cE '^[a-z]+\.') kexts"
  echo "Done. REBOOT, then: sudo $0 verify      (undo: sudo $0 uninstall; backup $BK)"
}

cmd_verify() {
  kmutil showloaded 2>/dev/null | grep -E 'PascalAccel|PascalGPU' | sed 's/^/  /'
  ioreg -r -c PascalAccel -l -w0 | grep -E '"(IOClass|MetalPluginName|MetalPluginClassName|PascalAccel[A-Za-z]*|NVAccelHeadless|IOMatchCategory)"' | sed 's/^/  /'
  echo "  debug.nvaccel_headless=$(sysctl -n debug.nvaccel_headless 2>&1) debug.nvaccelfb=$(sysctl -n debug.nvaccelfb 2>&1)"
  log show --last boot --predicate 'sender == "PascalAccel"' --style compact 2>/dev/null | tail -20
  cat > /var/tmp/mtlprobe.m <<'EOF'
#import <Metal/Metal.h>
int main(void) { @autoreleasepool {
  NSArray<id<MTLDevice>> *ds = MTLCopyAllDevices();
  printf("%lu Metal device(s)\n", (unsigned long)ds.count);
  for (id<MTLDevice> d in ds) printf("  %s  class %s  registryID 0x%llx\n", d.name.UTF8String, object_getClassName(d), d.registryID);
} return 0; }
EOF
  # named mtlprobe: always allow-listed by the plugin (NVMTLDevice.m:327)
  sudo -u "$U" xcrun clang -fobjc-arc -framework Metal -framework Foundation /var/tmp/mtlprobe.m -o /var/tmp/mtlprobe && sudo -u "$U" /var/tmp/mtlprobe
  echo "  plugin diagnostics: set NVMTL_LOG_PATH=/tmp/nvmtl.log for the test application"
}

cmd_uninstall() {
  sip_fs_off || die "SIP filesystem protection is on"
  rm -rf "$GB/NVMTLDriver.bundle" "$GB/nvmtl" "$GB/nvmtl-allow.txt" "$EXT/PascalAccel.kext"
  local NEW=$KC.pascalaccel-new
  if ls "$EXT"/*.kext /Library/Apple/System/Library/Extensions/*.kext 2>/dev/null | grep -q .; then
    kmutil create -n aux --allow-missing-kdk -a x86_64 --volume-root / -B $KB -S $KS "${REPOS[@]}" -A "$NEW" -z >/var/tmp/pascalaccel-kmutil.log 2>&1 \
      && mv -f "$NEW" "$KC" || die "aux KC rebuild failed"
  else rm -f "$KC"; fi
  ok "removed; REBOOT (boot-arg pascalaccel=1 can stay: the kext is gone)"
}

# Replace only the kext and rebuild the Aux KC (bundles, NVK and the allow-list stay as they are); then REBOOT.
cmd_kext() {
  sip_fs_off || die "SIP filesystem protection is on"
  [ -d "$KEXT" ] || die "no $KEXT (run build.sh)"
  exported
  local BK; BK=/Library/PascalAccel/backup-$(date +%Y%m%d-%H%M%S); mkdir -p "$BK"
  for x in "$EXT/PascalAccel.kext" "$KC"; do [ -e "$x" ] && ditto "$x" "$BK/$(basename "$x")"; done
  rm -rf "$EXT/PascalAccel.kext"; ditto "$KEXT" "$EXT/PascalAccel.kext"
  chown -R root:wheel "$EXT/PascalAccel.kext"; chmod -R 755 "$EXT/PascalAccel.kext"
  local NEW=$KC.pascalaccel-new; rm -f "$NEW"
  kmutil create -n aux --allow-missing-kdk -a x86_64 --volume-root / -B $KB -S $KS "${REPOS[@]}" -A "$NEW" -z \
    >/var/tmp/pascalaccel-kmutil.log 2>&1 || { tail -20 /var/tmp/pascalaccel-kmutil.log; die "aux KC build failed (backup $BK)"; }
  kmutil inspect -a x86_64 -A "$NEW" 2>/dev/null | grep dev.pascalmetal.PascalAccel >/dev/null || die "PascalAccel missing from the new aux KC"
  mv -f "$NEW" "$KC" || die "cannot publish $KC"
  ok "PascalAccel $(defaults read "$EXT/PascalAccel.kext/Contents/Info" CFBundleVersion 2>/dev/null) in the aux KC; REBOOT (backup $BK)"
}

case "${1:-}" in
  check) cmd_check;; opencore) cmd_opencore;; install) cmd_install;; verify) cmd_verify;; uninstall) cmd_uninstall;; kext) cmd_kext;;
  *) sed -n 2,12p "$0"; exit 2;;
esac
