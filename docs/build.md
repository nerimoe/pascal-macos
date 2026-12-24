# Build and install

Needs the target Mac (Intel, macOS 15 or 26, Command Line Tools) and rustup with `nightly-2026-10-15` and its `rust-src`
component. Keep build output outside the repository.

Everything here can be downloaded, except the PMU files:

> **The PMU files are not published.** Clock changes, compression and cutting the power in sleep need NVIDIA's signed PMU
> firmware from the 580 driver and data captured from that driver while it ran on this laptop. They are NVIDIA's, so they
> are not here. `rust/nvhw/src/pmu.rs` pins their sizes and fingerprints and refuses others: they belong to one VBIOS.
> Without them the kext builds, but the GPU stays at its start-up clocks. That variant was only compiled lately, not run.

## 1. Firmware

```
tools/repro/firmware.sh ~/pascal-fw/nvidia/gp108
```

This downloads the files from linux-firmware and checks them. `PGPU_FW_DIR` selects another directory. The PMU files, if you
have them, go into its `pmu/` directory; `pmu_firmware` in `rust/pascal-gpu-ffi/src/lib.rs` lists them.

## 2. PascalGPU.kext

```
cd kext/PascalGPU
export RUSTUP_TOOLCHAIN=nightly-2026-10-15
make CARGO="$(which cargo)"
make linkcheck CARGO="$(which cargo)"
```

With the PMU files, add `"CARGO_FEATURES=--features pmu"` to both `make` commands.

`linkcheck` uses sudo and installs nothing. Always run it: a missing kernel symbol only shows up there or at boot.

## 3. Metal plugin and translator

```
tools/repro/build-nullmoth-3.2.sh ~/pascal-build/userland
```

This clones NullMoth v3.2, applies `userland/nullmoth` and builds both. The installer also needs files from NullMoth's own 3.2 package:
download `nullmoth-nvidia-3.2.tar.gz` from
[its releases](https://github.com/nullmoth/nvidia-macos-driver/releases/tag/v3.2) and unpack it. Below, `$PKG` is its
`pkgroot` directory.

## 4. PascalAccel.kext and NVK

Copy `iofam` and `re` from `~/pascal-build/userland/kexts/NVRM/accel`, and NullMoth's `LICENSE` and `NOTICE`, to
`~/pascal-accel/nullmoth-accel`. Then run `kext/PascalAccel/build.sh linkcheck`. On macOS 26 set `NM_TAHOE=1` for the
build and the check.

macOS 26 no longer exports 35 IOAcceleratorFamily2 methods that PascalAccel inherits, and its `kmutil` links such a kext
without an error, so the kext would panic at boot. `kc_missing.py` (part of `linkcheck` and of `deploy.sh`) finds this.
`tahoe_fwd.h` forwards those methods through Apple's vtables. If a macOS update makes the check fail, or moves a vtable
slot, regenerate it with `gen_tahoe_fwd.py`.

NVK comes from a patched Mesa:

```
tools/repro/mesa-source.sh ~/src/mesa
```

Build it in a conda-forge environment, `~/mamba/envs/mesa`, with meson, ninja, clang, llvmdev, spirv-tools, glslang, mako, pyyaml
and pkg-config (we used LLVM 23.1.3), and with Rust on the `PATH`:

```
meson setup ~/mesa-build ~/src/mesa -Dbuildtype=release -Db_ndebug=true -Dplatforms= -Dvulkan-drivers=nouveau \
  -Dgallium-drivers= -Dopengl=false -Dgles1=disabled -Dgles2=disabled -Degl=disabled -Dglx=disabled -Dgbm=disabled \
  -Dllvm=enabled -Dshared-llvm=enabled -Dmesa-clc=enabled -Dprecomp-compiler=auto -Dspirv-tools=enabled -Dtools= \
  -Dvulkan-layers= -Dvideo-codecs= -Dzstd=disabled -Dlibunwind=disabled -Dvalgrind=disabled -Dbuild-tests=false \
  -Dxmlconfig=disabled -Dexpat=disabled -Dperfetto=false
ninja -C ~/mesa-build src/nouveau/vulkan/libvulkan_nouveau.dylib
python3 userland/mesa/scripts/bundle-nvk.py ~/mesa-build/src/nouveau/vulkan/libvulkan_nouveau.dylib ~/mamba/envs/mesa ~/pascal-build/nvk
```

The last command collects NVK and the libraries it needs into one directory.

## 5. OpenCore

Back up `config.plist` first.

1. Compile `acpi/SSDT-RP13PWR.dsl` with `iasl`, copy it to `EFI/OC/ACPI` and add it to `ACPI > Add`.
2. Add two entries to `ACPI > Patch`, each with `TableSignature` `SSDT`, `OemTableId` `NvdTable` and `Count` 1:
   - `14065F50533008` → `14065850533008`
   - `14065F50533308` → `14065850533308`
3. Copy `PascalGPU.kext` to `EFI/OC/Kexts` and add it to `Kernel > Add`.
4. `sudo OC_CFG=/Volumes/.../EFI/OC/config.plist tools/install/deploy.sh opencore` sets SIP, `SecureBootModel` and
   `pascalaccel=1`.
5. Add the other boot arguments listed in the [README](../README.md#what-it-changes-on-your-mac), then reboot. A build
   without the PMU files must not use the `-pgpu_` arguments.

## 6. Install the userland

```
sudo env PKG="$PKG" PLUGIN=~/pascal-build/userland/NVMTLDriver \
  XLATE=~/pascal-build/userland/libnvmtl_translate.dylib \
  NVK=~/pascal-build/nvk/libvulkan_nouveau.dylib tools/install/deploy.sh install
sudo python3 userland/mesa/scripts/install-nvk-runtime.py ~/pascal-build/nvk /Library/GPUBundles/nvmtl /Library/PascalAccel/nvk-backup
```

Reboot, then run `sudo tools/install/deploy.sh verify`.

[Running it](../README.md#running-it) explains how to check the driver and start programs on the MX250.

## 7. Update

| What changed | What to do | Reboot |
|---|---|---|
| Metal plugin | `sudo -v`, then `PLUGIN=~/pascal-build/userland/NVMTLDriver bash tools/install/install-nvmtl.sh plugin` | No |
| NVK | `install-nvk-runtime.py` as in step 6, with a new backup directory | No |
| PascalGPU | Run `make linkcheck`. Back up `EFI/OC/Kexts/PascalGPU.kext`, then replace it | Yes |
| PascalAccel | `sudo env KEXT=/path/to/PascalAccel.kext tools/install/deploy.sh kext` | Yes |
| Launcher | `tools/mx250run/build.sh` | No |
| macOS | Link-check both kexts again (steps 2 and 4), then rebuild the Auxiliary collection as for PascalAccel | Yes |

Programs that are already running keep the old plugin and NVK until they are reopened.
