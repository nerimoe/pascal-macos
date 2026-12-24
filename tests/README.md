# Tests

`tests/run.sh` runs everything that needs no GPU: the `nvhw` unit tests and tests that compile the real driver code
against stubs. Set `NULLMOTH_SOURCE` to the directory built by `tools/repro/build-nullmoth-3.2.sh` to include
the plugin tests.

| Directory | Contents | Needs |
|---|---|---|
| `driver/` | Failure handling in PascalGPU, `nvhw` and the Mesa backend | macOS, nightly Rust |
| `plugin/` | Metal plugin methods and installers, with CPU stubs | macOS; some need plugin source |
| `gpu/` | Direct tests of the kernel interface | MX250 and the driver |
| `vulkan/` | Small NVK programs | MX250 |
| `metal/` | Metal suite (`mtlsuite.m`), focused regressions, benchmarks | MX250 and the full install |

Programs for the MX250 are single files; build one with, for example:

```
clang -fobjc-arc -framework Foundation -framework Metal tests/metal/mtlprobe.m -o /tmp/mtlprobe
```

`metal/mpsgraph.m` compares 28 small MPSGraph networks with the Intel GPU. `metal/convtime.m` times convolutions. `metal/blur.m` and
`metal/imageconv.m` time MPS's image filters and can save the result for a comparison with `NVMTL_MPSIMAGE=0`.
`metal/shared_scoreboards.m` checks values loaded from slow and fast memory behind one scoreboard, `metal/shared_scoreboards_units.m` across execution units. `metal/conversions.m` checks
integer and float conversions exhaustively. `metal/lidvram.m` keeps checking patterns in VRAM, for
tests across sleep; `metal/sleep_compress.m` does so with compressed images. `metal/compress_fuzz.m` and
`metal/compress_msaa.m` compare compressed images with a model pixel by pixel. `metal/event_across_gpus.m` passes
surfaces between the MX250 and the other GPU with shared events. `metal/many_processes.m` holds the device
in N processes at once. `metal/encode_cost.m`
counts the driver's CPU cycles for a frame like Chrome's. The `*rate.m` tests measure instructions
([results](../docs/pascal-shader-core.md)).

`metal/mtlfault.m` and `metal/mtlrecover.sh` fault the GPU on purpose. Save your work before running them.
