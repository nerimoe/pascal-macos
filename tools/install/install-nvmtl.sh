#!/bin/bash
# Installs the translator built in ~/src/nullmoth-src/translator/wrapper and the plugin built in
# ~/src/nullmoth-src/plugin/out2 into /Library/GPUBundles (atomic renames, so running processes keep
# the old files), seals the complete bundle, then clears translator caches if needed.
# PLUGIN / XLATE may select artifacts from a separate build directory.
# Failed installation restores the complete previous bundle and sibling translator.
#   install-nvmtl.sh [translator|plugin|both]   (default both)
set -euo pipefail
what=${1:-both}
case "$what" in translator|plugin|both) ;; *) echo 'Usage: install-nvmtl.sh [translator|plugin|both]' >&2; exit 2;; esac
bundle=/Library/GPUBundles/NVMTLDriver.bundle
B=$bundle/Contents/MacOS
T=/Library/GPUBundles/nvmtl/libnvmtl_translate.dylib
plugin=${PLUGIN:-$HOME/src/nullmoth-src/plugin/out2/NVMTLDriver}
translator=${XLATE:-$HOME/src/nullmoth-src/translator/wrapper/target/release/libnvmtl_translate.dylib}
[ "$what" = translator ] || test -f "$plugin"
[ "$what" = plugin ] || { test -f "$translator"; test -f "$T"; }
test -f "$B/NVMTLDriver"
sudo -n true
mkdir -p "$HOME/pascal-nvmtl-backups"
backup=$(mktemp -d "$HOME/pascal-nvmtl-backups/install-$(date +%Y%m%d-%H%M%S)-XXXXXX")
sudo ditto "$bundle" "$backup/NVMTLDriver.bundle"
if [ "$what" != plugin ]; then sudo cp "$T" "$backup/libnvmtl_translate.dylib"; fi
echo "rollback backup: $backup"
rollback() {
  rc=$?
  trap - EXIT
  if [ "$rc" -ne 0 ]; then
    echo "installation failed; restoring $backup (failed bundle retained)" >&2
    sudo mv "$bundle" "$backup/failed-bundle" && sudo mv "$backup/NVMTLDriver.bundle" "$bundle" || exit 1
    if [ "$what" != plugin ]; then
      sudo cp "$backup/libnvmtl_translate.dylib" "$T.rollback-$$" && sudo mv -f "$T.rollback-$$" "$T" || exit 1
    fi
  fi
  exit "$rc"
}
trap rollback EXIT
if [ "$what" != plugin ]; then
  f=$translator
  nm -gU "$f" | grep -q _nvmtl_specialize_fc || { echo "translator lacks nvmtl_specialize_fc: wrong build?"; exit 1; }
  cp "$f" "$backup/xl.dylib"
  strip -x "$backup/xl.dylib"
  install_name_tool -id @rpath/libnvmtl_translate.dylib "$backup/xl.dylib"
  codesign -f -s - "$backup/xl.dylib"
  for d in "$B" /Library/GPUBundles/nvmtl; do
    sudo cp "$backup/xl.dylib" "$d/.xl.new" && sudo mv -f "$d/.xl.new" "$d/libnvmtl_translate.dylib"
  done
  echo "translator installed: $(shasum "$B/libnvmtl_translate.dylib" | cut -c1-12)"
fi
if [ "$what" != translator ]; then
  cp "$plugin" "$backup/plugin"
  codesign -f -s - "$backup/plugin"
  codesign --verify --strict "$backup/plugin"
  sudo cp "$backup/plugin" "$B/.NVMTLDriver.new" && sudo mv -f "$B/.NVMTLDriver.new" "$B/NVMTLDriver"
fi
# Legacy snapshots placed resources and backup executables in code directories.
for f in NULLMOTH-LICENSE NULLMOTH-NOTICE; do
  if [ -f "$bundle/Contents/$f" ]; then
    test ! -e "$bundle/Contents/Resources/$f"
    sudo mv "$bundle/Contents/$f" "$bundle/Contents/Resources/$f"
  fi
done
mkdir "$backup/legacy"
for f in Contents/NVMTLDriver.b3 Contents/libnvmtl_translate.dylib.b3 Contents/MacOS/.NVMTLDriver.r5 Contents/MacOS/.libnvmtl_translate.dylib.r5; do
  if [ -f "$bundle/$f" ]; then sudo mv "$bundle/$f" "$backup/legacy/$(basename "$f")"; fi
done
sudo codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
shasum -a 256 "$B/NVMTLDriver" "$B/libnvmtl_translate.dylib" | tee "$backup/installed-sha256.txt"
if [ "$what" != plugin ]; then
  sudo -n python3 - "$backup" <<'PY_CACHE'
import ctypes
import os
from pathlib import Path
import stat
import sys

lib = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
lib.copyfile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_uint32]
lib.renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]

def checked(function, *args):
    if function(*args) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))

def swap(a, b):
    # Darwin RENAME_SWAP keeps the live path present throughout publication.
    checked(lib.renamex_np, os.fsencode(a), os.fsencode(b), 2)

def rotate_caches(root, backup):
    pairs = []
    for name in ('aircache', 'spvcache'):
        source, saved = root / name, backup / name
        try:
            info = source.lstat()
        except FileNotFoundError:
            continue
        if not stat.S_ISDIR(info.st_mode) or saved.exists() or saved.is_symlink():
            raise RuntimeError('unsafe cache rotation: %s -> %s' % (source, saved))
        pairs.append((source, saved))
    swapped = []
    try:
        for source, saved in pairs:
            saved.mkdir()
            # COPYFILE_METADATA preserves ownership, mode, ACLs and xattrs,
            # without copying or walking any cached shader files.
            checked(lib.copyfile, os.fsencode(source), os.fsencode(saved), None, 7)
        for source, saved in pairs:
            swap(source, saved)
            swapped.append((source, saved))
    except BaseException as error:
        failures = []
        for source, saved in reversed(swapped):
            try:
                swap(source, saved)
            except OSError as restore_error:
                failures.append('%s: %s' % (saved, restore_error))
        if failures:
            raise RuntimeError('cache rollback failed; retained backups: ' + '; '.join(failures)) from error
        raise

rotate_caches(Path('/Library/GPUBundles/nvmtl'), Path(sys.argv[1]))
PY_CACHE
  echo "translator caches replaced; old cache directories retained in $backup"
fi
echo "signed bundle installed; restart client applications to load it"
