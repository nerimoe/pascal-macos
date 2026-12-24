# pascal-macos

[中文](README.zh-CN.md)

A Metal driver for the NVIDIA GeForce MX250 (Pascal, GP108) on an Intel hackintosh laptop running macOS Sequoia or Tahoe.
The Intel GPU keeps driving the screen. The MX250 appears as a second, headless Metal device that apps can select
for compute and off-screen rendering.

It is a personal, experimental project for **one machine**: MX250 `10de:1d13`, i7-10710U, macOS 15.7 or 26.7, OpenCore.
The VBIOS is pinned and the power sequence uses this laptop's GPIOs. Do not expect it to run elsewhere unchanged.

## What works

✅ works　⚠️ with limits　❌ not supported　🔑 needs the [PMU files, which you extract yourself](docs/pmu-files.md)

| Feature | State | Notes |
|---|---|---|
| Metal compute | ✅ | 123 of 125 suite cases pass, 2 are skipped |
| Metal off-screen rendering | ✅ | Apps can choose the MX250 to draw; the Intel GPU shows the result |
| Games | ✅ | Muse Dash and manosaba (Unity 6) tried, started with the launcher |
| Chrome | ✅ | With its sandbox on. Animated test page at 2600x1494: 60 frames/s, like the Intel GPU; with blur about 35, where the Intel GPU reaches 25 to 28 |
| llama.cpp | ✅ | The same 64 tokens as on the CPU |
| Geekbench 7.1.0 GPU | ✅ | All 11 workloads, score 11410 |
| Load in Activity Monitor | ✅ | |
| Recovery from a hung program | ✅ | Only the faulty program loses the GPU |
| Automatic clocks | ✅ 🔑 | Idle, nominal and boost, with temperature limits |
| Compression of video memory | ✅ 🔑 | Saves bandwidth, not space |
| Power-off in sleep, and wake | ✅ 🔑 | Video memory is saved and restored. The last 6 lid sleeps all woke; some needed the automatic second try |
| Many programs at once | ⚠️ | 0.9.8 ran out at about 62 programs. 0.9.9 raises the limit; not yet confirmed on the laptop |
| Showing frames on the screen | ⚠️ | They are copied from the MX250 to system memory first: 8 ms at 2880x1800, while the GPU draws the next frame |
| Games with anti-cheat | ❌ | The launcher injects code: do not use it with them |
| Displays connected to the MX250 | ❌ | |
| Video encoding and decoding | ❌ | Stays on the Intel GPU |
| Sparse textures | ❌ | |
| Other cards or laptops | ❌ | The driver accepts one VBIOS |

**Version:** PascalGPU in this repository is 0.9.9. It is built, unit-tested and link-checked, but has not run on the
laptop yet. The last version in real use is 0.9.8; the results above are from it and earlier ones, **all with
the PMU files**. Without them the GPU stays at its start-up clocks and is much slower.

There are no ready-made binaries: you have to [build](docs/build.md) it.

## Running it

### First installation

[Build and install](docs/build.md) has every step. In short:

1. Download the inputs, [extract the PMU files](docs/pmu-files.md) if you want them, then build the two kexts, the Metal plugin and the translator (steps 1 to 4).
2. **Back up the EFI partition**, change OpenCore, reboot (step 5).
3. Install the userland, reboot again (step 6).

### Check that the driver works

```
kmutil showloaded | grep -i pascal
ioreg -r -c PascalGPU -d 1 -l -w0 | grep -oE '"(SleepWakeState|CompressionLines|PascalGPUUtilization)" *= *[^,}]*'
clang -fobjc-arc -framework Foundation -framework Metal tests/metal/mtlprobe.m -o /tmp/mtlprobe && /tmp/mtlprobe
```

- The first lists `PascalGPU` and `PascalAccel` with their versions.
- In the second, `SleepWakeState` should be `awake` and `CompressionLines` `32769` (`0`: compression is off, the GPU still works).
- The third runs a small computation on the MX250 and checks the result.

### Run a program on the MX250

macOS gives programs the Intel GPU by default. Either choose the MX250 in the program, or use the launcher. Install it once:

```
tools/mx250run/build.sh        # into ~/Applications/MX250
```

| Program | How |
|---|---|
| Games and other apps | Open `~/Applications/MX250/用 MX250 打开.app` ("open with the MX250") and choose the app, or drop the app on it |
| Command line | `~/Applications/MX250/mx250run App.app\|program [arguments]` |
| Chrome | Quit it completely (Cmd+Q), then `~/Applications/MX250/mx250run "/Applications/Google Chrome.app" --use-angle=metal`. Opened normally, Chrome is back on the Intel GPU |
| Geekbench 7.1.0 | The GPU menu has no effect. Run `"/Applications/Geekbench 7.app/Contents/Resources/geekbench_avx2" --gpu Metal --gpu-platform-id 0 --gpu-device-id 1` |
| Your own code | Take the device whose name contains `NVIDIA` from `MTLCopyAllDevices()`. `MTLCreateSystemDefaultDevice()` returns the Intel GPU |

- **Did it work?** The terminal shows `mx250run: pid … NVIDIA …`; for the double-click app that line is in `/tmp/mx250run.log`. In
  Chrome, look at `chrome://gpu`. Activity Monitor's GPU History works too. Without that line the launcher had no effect on
  the program.
- **Frame rate:** put `MTL_HUD_ENABLED=1` in front of the command.
- **Do not use the launcher with anti-cheat games:** it injects code into the game.
- **The first run is slow** while shaders are translated. After that they come from the cache.

### Hide the MX250 from a program

Add a line `-ProcessName` (the name Activity Monitor shows) **above** the `*` in `/Library/GPUBundles/nvmtl-allow.txt`, then reopen the program.

### When something goes wrong

| Symptom | What to do |
|---|---|
| A program does not see the MX250 | Run the three checks above. If they pass, run `sudo dmesg \| grep PascalGPU`. `no free channel` means that too many programs hold the GPU: quit some. With 0.9.9 and the current NVK each program takes half as much |
| One program's graphics stop working | Only that program lost the GPU. Reopen it |
| Chrome gets very slow and `chrome://gpu` shows software rendering | Its GPU process crashed several times. Quit Chrome completely and reopen it |
| The GPU is unusable after a wake | Look at `SleepWakeState` in the second check. If it is not `awake`, reboot |
| You need a log | `NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH=/tmp/nvmtl.log ~/Applications/MX250/mx250run …`. Without the first variable the second is ignored |
| The Mac does not boot, or you want it all gone | See [Undo](#undo) |

After a macOS or driver update, see [Build and install](docs/build.md#7-update).

## How it fits together

```
Metal app
  └─ NVMTLDriver.bundle        NullMoth 3.2's Metal plugin + userland/nullmoth patches
       ├─ libnvmtl_translate   AIR → SPIR-V
       └─ libvulkan_nouveau    Mesa NVK/NAK + userland/mesa (backend for this kernel driver)
PascalAccel.kext               registers the headless Metal device (Auxiliary kernel collection)
PascalGPU.kext                 the driver: IOKit shell in C++, hardware code in Rust (injected by OpenCore)
SSDT-RP13PWR                   switches the GPU's power in sleep
```

| Directory | Contents |
|---|---|
| `kext/` | `PascalGPU` and `PascalAccel` |
| `rust/` | `nvhw` (hardware code), `pascal-gpu-ffi` (kext library) |
| `include/` | Kernel–userland interface |
| `userland/` | Mesa backend and patches, NullMoth patches |
| `acpi/` | Our SSDT source |
| `tests/` | [Tests](tests/README.md) |
| `tools/` | `install/`, `repro/` (builds), `mx250run/` (launcher), `pmu/` (PMU files) |
| `docs/` | [Build and install](docs/build.md), [PMU files](docs/pmu-files.md), [architecture](docs/architecture.md), [hardware specs](docs/spec/) |

## What it changes on your Mac

The sealed system volume is **not** modified, and no launch daemons, login items, sudoers or sysctl files are added.

### OpenCore (EFI partition)

| Change | Purpose |
|---|---|
| `Kexts/PascalGPU.kext` | The driver |
| `ACPI/SSDT-RP13PWR.aml`, plus renames of RP13 `_PS0`/`_PS3` to `XPS0`/`XPS3` in the SSDT `NvdTable` | GPU power in sleep |
| The SSDT that switched the MX250 off at boot (`SSDT-NDGP_OFF-AOAC`) is disabled | The GPU has to be on |
| `csr-active-config` = `0x0A03` | **Lowers system security.** Turns off SIP's kext-signing, kext-approval, filesystem and authenticated-root protections. This laptop already ran with `0x0803`; only the kext-approval bit (`0x200`) is new |
| `SecureBootModel` = `Disabled` | Needed for kexts Apple did not sign. Already set on this laptop |

| Boot argument | Purpose |
|---|---|
| `pascalaccel=1` | Lets PascalAccel start |
| `-pgpu_pmu -pgpu_power` | Signed PMU firmware and automatic clocks |
| `-pgpu_retained_s3 -pgpu_d3cold` | Sleep support, and cutting the power in sleep |
| `agdpmod=ignore applbkl=1` | WhateverGreen: keeps screen brightness working while the MX250 is on |

### macOS

| Path | Contents |
|---|---|
| `/Library/Extensions/PascalAccel.kext` | Kext |
| `/Library/KernelCollections/AuxiliaryKernelExtensions.kc` | Rebuilt to include PascalAccel |
| `/Library/GPUBundles/NVMTLDriver.bundle` | Metal plugin |
| `/Library/GPUBundles/nvmtl/` | NVK, Vulkan loader, translator, and shader caches. The caches are **writable by every user** and can grow to hundreds of MB |
| `/Library/GPUBundles/nvmtl-allow.txt` | Which processes see the MX250: all except WindowServer and loginwindow |
| `/Library/PascalAccel/` | Backups made by the installer |

This project changes no macOS preferences. The lid and fan fixes for the same laptop, including one `powerd` setting,
are a separate project, LidSleep.

### Undo

1. `sudo tools/install/deploy.sh uninstall` removes the files above except the backups, and rebuilds the collection.
2. In OpenCore, remove `PascalGPU.kext`, `SSDT-RP13PWR`, the two renames and the boot arguments. Re-enable the SSDT
   that switches the MX250 off.
3. Restore your previous `csr-active-config` and `SecureBootModel`, then reboot.
4. Optionally delete `/Library/PascalAccel`.

If the Mac does not boot, remove `pascalaccel=1` or disable `PascalGPU.kext` from another system, or hold Shift in the
OpenCore picker while starting macOS (safe mode does not load PascalAccel).

## Licences

See [LICENSE.md](LICENSE.md). In short:

- Our own code, including the kernel driver, is MIT. The Rust part follows nouveau's nvkm.
- `PascalAccel` and the plugin patches derive from NullMoth: PolyForm Noncommercial 1.0.0, **no commercial use**. Translator
  patches: LGPL-3.0-or-later.
- NVIDIA firmware is not in the repository. The build compiles it into the kext, and it keeps NVIDIA's licence.

Not affiliated with NVIDIA, Apple or NullMoth.
