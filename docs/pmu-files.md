# Getting the PMU files

[中文](pmu-files.zh-CN.md)

On Pascal, only firmware signed by NVIDIA may change clocks and voltage, set up compression, or prepare the GPU for a power cut
in sleep. It runs on the PMU, a small processor in the GPU. The driver needs 25 files for it. They are NVIDIA's, so this
repository does not have them, but you can get them yourself:

| Files | From | Work |
|---|---|---|
| 7: the signed firmware (`image`, `desc`, `sig`, `sec2-*`, `acr-load`) | NVIDIA's Linux driver 580.178.04, a download | A few minutes on any computer |
| 18: the board's configuration (`object-setup`, `thermal-rm-init-body`) and memory-clock scripts (all others) | A recording of that driver starting on the laptop | Needs Linux on the laptop |

**Keep the files to yourself**, and do not publish a kext that contains them.

## Will they work on your machine?

Only on the laptop this driver was written for, or one with the **same video BIOS**. The driver compares the VBIOS and refuses
others. The clocks, the voltages (`CoreState` in `rust/nvhw/src/pmu.rs`) and the power-off sequence are fixed for this board too.

> **Do not remove these checks to try another card.** The scripts retrain the memory and the driver sets the core voltage. Wrong
> values can hang the machine, and damage cannot be ruled out. A port has to derive every value again.

## 1. The signed firmware

Needs Python 3, and a `tar` that can read zstd (macOS has one).

```
curl -LO https://us.download.nvidia.com/XFree86/Linux-x86_64/580.178.04/NVIDIA-Linux-x86_64-580.178.04.run
echo "5975a86ee45bffcb626f51ae33d1169b108186a2ea47ad651e72f13fa4b6d6f9  NVIDIA-Linux-x86_64-580.178.04.run" | shasum -a 256 -c
tail -n +1019 NVIDIA-Linux-x86_64-580.178.04.run | tar xf - ./kernel/nvidia/nv-kernel.o_binary
python3 tools/pmu/extract_driver.py kernel/nvidia/nv-kernel.o_binary ~/pascal-fw/nvidia/gp108/pmu
```

On Linux, `sh NVIDIA-Linux-x86_64-580.178.04.run -x` unpacks everything instead of the `tail` line.

The script knows this one version and checks every file. Other versions of the driver do not fit: the data in step 2 belongs to
this firmware.

## 2. Record the driver

NVIDIA's driver sends the other files to the GPU while it starts. Linux can record that with `mmiotrace`.

1. Start Linux on the laptop, from a USB stick for example. Turn Secure Boot off.
2. Block nouveau (`modprobe.blacklist=nouveau` on the kernel command line).
3. Install 580.178.04 with its proprietary kernel module: `sh NVIDIA-Linux-x86_64-580.178.04.run -M proprietary`. Pascal does not work with the open
   one.
4. Switch to a text console and make sure that nothing uses the MX250: no desktop on it, no `nvidia-persistenced`. The `nvidia` module must not
   be loaded.
5. Run, as root:

   ```
   tools/pmu/trace.sh /root/mx250-trace
   ```

It takes a little over a minute, and the machine is slow meanwhile. At the end it prints the state of the GPU: `P8` and `405 MHz` memory
clock mean that the driver has gone through all the clock steps. If it still shows a higher clock, increase `sleep 60` and record again.

`mmiotrace.txt` was 55 MB for us. It holds more than you need, such as addresses of your hardware: do not publish it either.

## 3. Take the files out of the recording

On any computer:

```
python3 tools/pmu/extract_trace.py mmiotrace.txt ~/pascal-fw/nvidia/gp108/pmu
```

It writes 18 files and compares them with the fingerprints in `rust/nvhw/src/pmu.rs`:

| Result | Meaning |
|---|---|
| `as pinned` | Exactly the tested file |
| `not pinned` | `object-setup` and `thermal-rm-init-body`: the driver only checks their layout |
| `same writes, other delays` | The same register writes, with the pauses of your recording. **Expected**, because every recording has its own timing. Put the line it prints into `pmu.rs` in place of the one with that name |
| `DIFFERENT CONTENT` | Another board, VBIOS or driver version, or a bad recording. **Stop here** |

If it reports lost events, record again with a larger `buffer_size_kb` in `trace.sh`.

## 4. Build and check

Build the kext with `"CARGO_FEATURES=--features pmu"` ([step 2](build.md#2-pascalgpukext)). It embeds the files, and the build
stops if one is missing. Use the `-pgpu_` boot arguments from the [README](../README.md#what-it-changes-on-your-mac).

After the reboot:

```
ioreg -r -c PascalGPU -d 1 -l -w0 | grep -oE '"(SleepWakeState|CompressionLines|DynamicCorePower)" *= *[^,}]*'
```

`DynamicCorePower` should be `Yes`, `CompressionLines` `32769` and `SleepWakeState` `awake`. If not, `sudo dmesg | grep PascalGPU` says
which step failed. To get a machine that no longer starts going again, see [Undo](../README.md#undo).

## What has been tested

- Step 1, on macOS: the seven files are identical to the ones in use.
- Step 3, with our recording: all 18 files are identical to the ones in use, also with other PCI addresses in the recording. It
  notices missing lines and a recording that ended too early.
- **Not tested:** step 2 as written here. Our recording was made with a longer version of `trace.sh` that also ran an OpenCL
  program. There is only this one recording, so files from a second one have never run on the GPU.

## How it works

The driver shares a surface of 2 MiB in video memory with the PMU. It writes 2 KiB commands into queues there and moves a queue head
(`0x10a4a0`, `0x10a4a4`). `extract_trace.py` follows these writes from the moment the PMU starts:

- 20 commands hand over the board's tables: performance states, power, voltage, thermal limits, clocks. Together with the tables they are
  `object-setup.bin`.
- Each memory-clock step is a script that the PMU runs (`seq-*`, `runtime-seq-*`), plus register writes by the CPU before and after it
  (`memory-pre-*`, `memory-post-*`). Start-up has two, 405 and 3504 MHz. An idle GPU goes down in three: 2505, 810, 405 MHz.
- `memory-init.bin` is what the CPU writes to the memory controller before the first command.
