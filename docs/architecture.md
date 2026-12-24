# Architecture

```
Metal app (any process except WindowServer; sandboxed apps included)
  └─ NVMTLDriver.bundle     NullMoth 3.2 plugin + userland/nullmoth
       ├─ libnvmtl_translate   AIR → SPIR-V
       ├─ libLLVM              inlines, unrolls and cleans up AIR before translation
       └─ libvulkan_nouveau    Mesa NVK/NAK 17ca6174 + userland/mesa
            └─ IOServiceOpen(PascalAccel, 'PGPU') ────────────┐
PascalAccel.kext (headless IOAccelerator, Auxiliary KC)       │ creates PascalGPUUserClient and attaches it to
  └─ MetalPluginName → NVMTLDriver                            │ itself: sandboxes allow IOAccelerator clients
PascalGPU.kext (injected by OpenCore)  ◄──────────────────────┘
  ├─ PascalGPUUserClient       one GPU address space per connection (include/pascal_gpu_uapi.h)
  └─ Rust nvhw                 bring-up, 127 address spaces, 127 channels, power, recovery
```

- **Memory.** VRAM is not CPU-mappable. Anything the CPU can see (Shared buffers, staging) is system memory.
- **Compression.** 0.9.8 turns on lossless colour and depth compression (`rust/nvhw/src/cbc.rs`). It saves bandwidth,
  not memory. The tag storage (2.4 MiB for 2 GiB) can only be registered by the signed PMU, which wants it at least
  384 MiB below the protected region. Every 64 KiB of VRAM has one tag line; 64 KiB and 2 MiB pages with a compressible
  kind use it, 4 KiB pages fall back to the plain kind. If the setup fails, the GPU runs without compression and the
  `BringupLog` property says why. `NVK_DEBUG=no_compression` turns it off for a process.
- **Locks.** Every selector except WAIT runs under a per-client lock, then the GPU lock. WAIT sleeps without them.
- **Firmware.** NVIDIA 580's signed ACR, SEC2 and PMU images start FECS/GPCCS. The PMU runs the captured voltage, clock
  and GDDR5 scripts; the VBIOS is pinned. `-pgpu_pmu` and `-pgpu_power` turn this on.
- **Power.** A 100 ms timer picks idle, nominal or boost clocks from pending work and temperature. At 70 °C boost drops
  to nominal, at 80 °C to idle. A PMU or sensor failure stops the GPU until a cold restart.
- **Sleep.** Clients are frozen, work is drained (channels still busy after 2 s are killed), VRAM in use is copied to
  RAM, and ACPI cuts the GPU's power. On wake the GPU is started cold and VRAM and channels are put back.
- **Faults.** `service` maps MMU faults, PBDMA errors and context-switch timeouts to a channel, disables it, resets GR
  and resubmits the runlist without it. A channel that will not leave GR when another is freed, or that holds GR for
  60 s without finishing a submission, is removed the same way. Only its process loses the device.
- **Over-reads.** Metal kernels read past the end of buffers, so nvkmd/pascal binds 64 KiB of zeroes after every range.
- **fp16.** NAK widens 16-bit float math to 32 bits on Pascal; NVK advertises `shaderFloat16`.

Register-level notes: [docs/spec](spec/).
