# GP108 (NV138) bring-up spec: from "devinit done" to a CE copy, a host semaphore and a non-stall interrupt

Status: implementation spec, derived from reading nouveau (Linux 7.3-rc7) and the Mesa NVIDIA class headers.
Hardware probing is still needed for the values marked **PROBE**. Items marked **[UNVERIFIED]** do not come from
nouveau or Mesa. They are recalled from NVIDIA's open headers (nvgpu/open-gpu-doc) and need checking on the GPU.

* Source tree: Linux 7.3-rc7, `drivers/gpu/drm/nouveau`. Every citation `path:line` is relative to that directory, for
  example `nvkm/subdev/mc/gp100.c:48`.
* Class headers: Mesa 17ca6174, `src/nouveau/headers/nvidia/classes/{clc06f.h,clc1b5.h}`.
* Notation: `wr(a, v)` is a 32-bit BAR0 write; `rd(a)` is a BAR0 read; `mask(a, m, v)` is `wr(a, (rd(a) & ~m) | v)`.
  `wait(cond, 2 s)` polls with a timeout, as `nvkm_msec(device, 2000, ...)` does. "inst" memory is VRAM that nouveau
  allocates through instmem (`nv50_instobj_new` → `nvkm_ram_get(..., back=true)`, which allocates top-down).

---

## 0. Executive summary (what is actually needed for the goal)

For GP108, nouveau's path to "CE copy + host semaphore + non-stall interrupt" uses this function-pointer resolution
(`nvkm/engine/device/base.c:2245` `nv138_chipset`):

| subdev / engine | ctor | functions that matter on this path | needed? |
|---|---|---|---|
| top | `gk104_top_new` | `gk104_top_parse` | **yes** (engine/runlist/reset/intr ids) |
| pci | `gp100_pci_new` | `gp100_pci_msi_rearm` (BAR0 0x88704=0) | **yes** if MSI |
| privring | `gm200_privring_new` | intr only (`gk104_privring_intr`), no init | intr handler only |
| fuse | `gm107_fuse_new` | read 0x21100+x | no |
| mc | `gp100_mc_new` | `nv50_mc_init`, `gp100_mc_intr*`, `gk104_mc_reset` map, `nv04_mc_device` | **yes** |
| bus | `gf100_bus_new` | `gf100_bus_init/intr` | recommended |
| timer | `gk20a_timer_new` | **no `.init`**; only `nv04_timer_time` | optional |
| imem | `nv50_instmem_new` | PRAMIN slow path, BAR2 fast path | **yes** (concept) |
| fb | `gp102_fb_new` (+ `gp102_ram_new`) | `gm200_fb_init`, `gp100_fb_init_remapper`, `gm200_fb_init_page`, `gf100_fb_sysmem_flush_page_init`, `gp100_ram_init` | **yes** (except ram_init, see §5) |
| ltc | `gp102_ltc_new` | `gp100_ltc_oneinit`, ZBC clears, `gp100_ltc_init` (empty) | read counts only; ZBC skippable |
| mmu | `gp100_mmu_new` | `gp100_vmm` (VER2 4-level + dual PD0) | **yes** |
| bar | `gm107_bar_new` | `gf100_bar_oneinit`, `gf100_bar_bar{1,2}_init`, `gm107_bar_bar{1,2}_wait`, `g84_bar_flush` | BAR1 **yes**; BAR2 optional |
| fault | `gp100_fault_new` | buffer is only enabled on user request | **skip** |
| pmu | `gp102_pmu_new` | `gm200_pmu_nofw`: no firmware, no init | skip |
| acr / sec2 / gr / nvdec / disp | | | skip (CE does not need them) |
| ce | `gp102_ce_new` | only `.intr = gp100_ce_intr`, sclass `PASCAL_DMA_COPY_B` | **yes** (reset bit, intr) |
| dma | `gf119_dma_new` | not used by Fermi+ GPFIFO channels (ctxdma = 0) | skip |
| fifo | `gp100_fifo_new` | `gk104_fifo_*`, `gk208_runq`, `gp100_runl`, `gk110_cgrp`, `gm107_chan` | **yes** |

Most important findings:

1. **The PTIMER is not programmed by nouveau on GP108.** `gk20a_timer` has no `.init` (`nvkm/subdev/timer/gk20a.c:27`).
   Only `nv04_timer_time()` writes the current ns time to 0x9410/0x9400. The divider comes from VBIOS devinit.
   (STATUS.md says nouveau programs the divider; that is wrong for GP108.)
2. **Compression/CBC, ZCULL, fault buffer, PMU firmware and ACR are not needed.** nouveau itself does not set up CBC
   on Pascal without GSP (`nvkm/subdev/ltc/gp100.c:42-55`, `nvkm/subdev/mmu/vmmgp100.c:468-488`).
3. **nouveau's non-stall delivery on GP108 is not the PMC non-stall tree.** The MC data table puts every source,
   FIFO included, in leaf 0 (`nvkm/subdev/mc/gp100.c:29-44`). The non-stall event is PFIFO_INTR_0 bit 31, routed to the
   stall tree by enabling bit 31 in 0x2140 (`nvkm/engine/fifo/gf100.c:440-448`, `gk104.c:717-721`). See §10.
4. Every channel is placed in a hardware TSG (`gp100_fifo.cgrp.force = true`, `nvkm/engine/fifo/gp100.c:114-136`).
   The runlist therefore holds a TSG header followed by the channel entry.
5. A CE needs **no context in the instance block** (`gk104_engn_ce` has no `.ctor`/`.bind`, `nvkm/engine/fifo/gk104.c:281`).
6. USERD lives in VRAM, and PFIFO must be told its BAR1 location (0x2254). CPU writes GP_PUT through BAR1. BAR1 is
   therefore required; BAR2 is not.

---

## 1. Identification, constants and resources

* `boot0 = rd(0x000000)`; `chipset = (boot0 & 0x1ff00000) >> 20` = 0x138 and `chiprev = boot0 & 0xff`
  (`nvkm/engine/device/base.c:3190-3215`). `card_type = GP100` because `chipset & 0x1f0 == 0x130`.
* Crystal (`nvkm/engine/device/base.c:3384-3399`): `strap = rd(0x101000) & 0x00400040`. The value maps 0 → 13500 kHz,
  0x40 → 14318, 0x400000 → 27000, 0x400040 → 25000. On GP108 only the (unused) nv41 timer formula would use it.
* PCI BAR → nouveau id (`nvkm/engine/device/pci.c:1564-1581`): BAR0 = PRI (MMIO, 16 MiB). PCI BAR1 (64-bit) = `NVKM_BAR1_FB`
  (256 MiB). PCI BAR3 (the next 64-bit BAR) = `NVKM_BAR2_INST` (32 MiB).
* PRAMIN (`nvkm/subdev/instmem/nv50.c:61-99,418`): `wr(0x1700, (vram_addr & ~0xfffff) >> 16)`, then access
  `0x700000 + (vram_addr & 0xfffff)`. nouveau always aligns the window to 1 MiB.
* VRAM size (`nvkm/subdev/fb/gp102.c:44-56`): `d = rd(0x100ce0)`; `size = ((d>>4)&0x3f) << ((d&0xf)+20)`; if `d & 0x40000000`
  then `size = size/16*15`.
* VRAM allocator range (`nvkm/subdev/fb/ramgp102.c:12-31`): nouveau allocates only from `[256 KiB, size - 1 MiB)`.
  The bottom 256 KiB is VGA and the top 1 MiB holds VBIOS/reserved data. Use the same window.

---

## 2. nouveau's device init order and what each step does on GP108

### 2.1 Ordering mechanics

* Subdevs are constructed in `include/nvkm/core/layout.h` order and linked into `device->subdev` in that order:
  TOP, (VFN), PCI, VBIOS, DEVINIT, PRIVRING, GPIO, I2C, FUSE, (MXM), MC, BUS, TIMER, INSTMEM, FB, LTC, MMU, BAR, FAULT, ACR,
  PMU, (VOLT, ICCSENSE), THERM, CLK, ..., then engines BSP.., CE0..CE3, DISP, DMAOBJ, FIFO, GR, ..., NVDEC0, SEC2, SW.
* Plain subdevs start with refcount 1, so `nvkm_device_init` initialises them. **Engines start with refcount 0**
  (`nvkm/core/engine.c:165-173`), so FIFO and CE are initialised only on first use: `nvkm_subdev_ref` →
  `nvkm_subdev_init_` → oneinit + init (`nvkm/core/subdev.c:137-225`).
* `oneinit` runs lazily before the first `init` (`nvkm/core/subdev.c:114-167`). FB's oneinit runs early, during preinit
  (`nvkm_fb_mem_unlock` → `nvkm_subdev_oneinit`, `nvkm/subdev/fb/base.c:138-175`).
* `nvkm_subdev_fini()` always ends with `nvkm_mc_reset(device, type, inst)` (`nvkm/core/subdev.c:85`). This pulses the
  subdev's PMC_ENABLE bit. Because `nvkm_device_init` runs a full `nvkm_device_fini` between preinit and init, **every
  engine with a reset bit is reset once during init.**

### 2.2 The sequence (`nvkm/engine/device/base.c:2993-3083`)

```
nvkm_device_init():
  nvkm_device_preinit():
    nvkm_intr_unarm()                         -> MC: wr(0x180,~0); wr(0x184,~0)          [§4.3]
    for subdev in list: subdev->preinit()
        DEVINIT: gf100_devinit_preinit: post = !(rd(0x2240c) & 2)          (=false for you)
                 nvkm_lockvgac(false)        (VGA CR unlock; display only, skip)
        FB:      nvkm_fb_preinit -> wr(0x100c10, flush_page_dma >> 8)        [§5.1]
        FIFO:    nvkm_fifo_preinit -> nvkm_mc_reset(FIFO): TOP not parsed yet, so the
                 gk104_mc_reset map gives 0x100 -> mask(0x200,0x100,0); mask(0x200,0x100,0x100); rd(0x200)
        (CE, GR, ... engine preinit: none)
    nvkm_devinit_post(): post==false -> skips DEVINIT, then gm107_devinit_disable():   [§3.2]
        r = rd(0x21c00): bit0 -> delete CE0, bit2 -> delete CE2;  rd(0x21c04) bit0 -> delete DISP
    nvkm_top_parse()                          [§3]
    nvkm_fb_mem_unlock(): FB oneinit (ram ctor, mmu_rd/mmu_wr buffers) + VPR check   [§5.1]
  nvkm_device_fini(POWEROFF): reverse list; each subdev ->fini, then nvkm_mc_reset(type,inst)
        resets every TOP device that has a reset bit (CE*, GR, NVDEC, SEC2...) and FIFO (0x100)
        (PMU uses map 0x2000 with noauto=true, so it is NOT reset)
        nvkm_intr_unarm()
  nvkm_intr_rearm()   -> registers legacy handlers and enables MC mask bits      [§4.3]
  for subdev in list (refcount>0): oneinit (if not done) + init
        PCI   : MSI rearm  wr(0x88704, 0)
        DEVINIT: nv50_devinit_init (DCB scripts only when post==true -> no-op)
        PRIVRING (gm200): no init
        MC    : wr(0x200, 0xffffffff)
        BUS   : wr(0x1100, 0xffffffff); wr(0x1140, 0x0000000e)
        TIMER : wr(0x9410, ns>>32); wr(0x9400, ns); no alarms -> wr(0x9140, 0)
        INSTMEM: nvkm_bar_bar2_init() -> no-op (BAR oneinit has not run yet)
        FB    : ram init, flush page, mmu dbg buffers, remapper off, big page select   [§5]
        LTC   : read LTC/LTS counts; ZBC table clears                             [§5.3]
        MMU   : memory type table only, no HW
        BAR   : oneinit = build BAR2 VMM, enable BAR2 (0x1714); build BAR1 VMM
                init    = enable BAR1 (0x1704)                                    [§7]
        FAULT : oneinit allocates the fault buffer and pins it in BAR2; no HW enable  [§11]
        ACR/PMU/THERM/CLK/...: not needed for this goal
  (later, first channel creation -> FIFO oneinit + init, CE0..n get referenced)   [§8]
```

### 2.3 Recommended Rust order (same semantics, only what the goal needs)

1. PCI: enable memory space + bus mastering; enable MSI (one vector).
2. MC: `wr(0x180,0xffffffff)`, `wr(0x184,0xffffffff)` (all interrupts off).
3. Parse TOP (§3). Read fuse 0x21c00 to know which CEs exist.
4. FB oneinit equivalent: compute VRAM size; set up a VRAM allocator on `[256K, size-1M)`; allocate two 128 KiB
   "MMU debug" buffers. VPR check (§5.1).
5. Reset pass: pulse PMC_ENABLE (0x200) for FIFO (bit 8) and for the chosen CE (TOP reset bit). nouveau also pulses
   GR, NVDEC, SEC2 and the other CEs.
6. `wr(0x88704, 0)` (MSI rearm), `wr(0x200, 0xffffffff)`.
7. BUS init. Timer: optional `nv04_timer_time`.
8. FB init (§5.2). Skip `gp100_ram_init` (§5.2, step a) unless you implement the VBIOS init-script interpreter.
9. LTC: read 0x12006c and 0x17e280 (counts). ZBC clears are optional.
10. Build the BAR1 VMM (and optionally the BAR2 VMM), write the BAR instance blocks, enable (§6, §7).
11. FIFO oneinit and init (§8.2-8.4). Enable MC bit 8 (FIFO) and the CE intr bit in 0x160.
12. Build the channel VMM, instance block, RAMFC, USERD, runlist; bind, enable, submit (§8.5-8.8).
13. Push the CE methods + host semaphore + NON_STALL_INTERRUPT and kick (§9). Observe the semaphore and the IRQ (§10).

---

## 3. TOP device-info table (gk104 format) — `nvkm/subdev/top/gk104.c:29-117`

Read 64 words `d = rd(0x022700 + i*4)` for i in 0..64. One "device" record accumulates over consecutive words until
a word with bit 31 **clear** ends it. Every record starts with
`{type=NR, inst=-1, addr=0, fault=-1, engine=-1, runlist=-1, reset=-1, intr=-1}` (`nvkm/subdev/top/base.c:27-42`).

| `d & 3` | kind | fields |
|---|---|---|
| 0 | NOT_VALID | skip the word with `continue`. This also skips the bit-31 check, so the record stays open. |
| 1 | DATA | `inst = (d>>26)&0xf`; `addr = d & 0x00fff000` (PRI base); if `d & 4`: `fault = (d>>3)&0x7f` (MMU engine id) |
| 2 | ENUM | if `d & 0x20`: `engine = (d>>26)&0xf` (host engine id, used in 0x2640+id*8);<br>if `d & 0x10`: `runlist = (d>>21)&0xf`;<br>if `d & 0x08`: `intr = (d>>15)&0x1f` (bit in PMC_INTR 0x100);<br>if `d & 0x04`: `reset = (d>>9)&0x1f` (bit in PMC_ENABLE 0x200) |
| 3 | ENGINE_TYPE | `type = (d>>2) & 0x1fffffff` |

When a word has bit 31 = 0 the record closes, and `type` is translated:
0→GR, 1→CE0, 2→CE1, 3→CE2, 8→MSPDEC, 9→MSPPP, 0xa→MSVLD, 0xb→MSENC, 0xc→VIC, 0xd→SEC2,
0xe→NVENC[inst], 0xf→NVENC1, 0x10→NVDEC[inst], 0x12→IOCTRL[inst], **0x13→CE[inst] (Pascal LCE)**, 0x14→GSP, 0x15→NVJPG[inst].
Unknown types keep `type=NR` but still occupy a record.

Derived uses:
* PMC_ENABLE bit for (type, inst): `BIT(reset)` (`nvkm_top_reset`, `nvkm/subdev/top/base.c:61-74`). If there is no TOP
  entry, the fallback map `gk104_mc_reset` gives FIFO→0x100 and PMU→0x2000 (noauto) (`nvkm/subdev/mc/gk104.c:27-31`).
* PMC_INTR bit: `BIT(intr)` (`nvkm_intr_xlat`, `nvkm/core/intr.c:29-72`).
* Runlists: one per distinct `runlist` value (`gk104_fifo_runl_ctor`, `nvkm/engine/fifo/gk104.c:756-799`).
* MMU fault id: `fault` (`nvkm_runl_add` → `nvkm_top_fault_id`).

**PROBE**: dump all 64 words and the decoded records. GP108 typically has GR on runlist 0 plus a set of LCEs (type
0x13) spread over runlists, with NVDEC and SEC2 on their own runlists. The exact values (CE reset/intr bits, CE runlists)
must be read from hardware. Do not hardcode them.

**Choice of runlist for the CE channel** (nouveau `nvif_fifo_runlist_ce`, `include/nvif/fifo.h:10-17`;
`nouveau_drm.c:337-352`): `runm_gr` = mask of runlists that contain GR; `runm_ce` = mask of runlists that contain a CE.
`runm = runm_ce & ~runm_gr`, or `runm_gr` if that is empty. Use `runlist = ffs(runm)-1`, `runq = 0`.
On a runlist with 2 PBDMAs, nouveau gives each runq its own LCE: the n-th CE on the runlist belongs to runq n
(`nvkm_uchan_sclass`, `nvkm/engine/fifo/uchan.c:204-228`).

---

## 4. MC (gp100) — `nvkm/subdev/mc/gp100.c`, `nv04.c`, `nv50.c`, `base.c`

### 4.1 Engine enable / reset

* Init: `wr(0x200, 0xffffffff)` (`nv50_mc_init`, `nvkm/subdev/mc/nv50.c:41-45`).
* Reset of (type, inst) (`nvkm_mc_reset`, `nvkm/subdev/mc/base.c:72-80`; `nv04_mc_device_*`, `nvkm/subdev/mc/nv04.c:34-52`):
  ```
  m = top_reset_bit(type,inst) ? BIT(bit) : fallback_map(type)    // FIFO -> 0x100
  mask(0x200, m, 0)            // disable
  mask(0x200, m, m); rd(0x200) // enable + posting read
  ```
  nouveau inserts no delay between the two writes.
* PBDMA enable register: `wr(0x204, pbdma_mask)` (done by FIFO init, §8.3).
* The status note "0x200: 0x40002020 → 0x00002121 after devinit" is expected. nouveau then writes 0xffffffff, and
  unimplemented bits read back as 0.

### 4.2 Interrupt registers (gp100)

| reg | meaning (leaf 0 = stall, leaf 1 = non-stall) |
|---|---|
| 0x100 + leaf*4 | PMC_INTR(leaf) status, read-only, level (`nv04_mc_intr_pending`, `nvkm/subdev/mc/nv04.c:94-107`) |
| 0x160 + leaf*4 | PMC_INTR_EN_SET(leaf): write 1s to enable (`gp100_mc_intr_allow`, `gp100.c:48-53`) |
| 0x180 + leaf*4 | PMC_INTR_EN_CLEAR(leaf): write 1s to disable (`gp100_mc_intr_block`, `gp100.c:56-61`) |

nouveau registers 2 leaves (`intr_nonstall = true`, `nvkm/subdev/mc/base.c:127-147`), but every source in
`gp100_mc_intrs` (`gp100.c:29-44`) uses **leaf 0**:

| bits (leaf 0) | source | handler | legacy (auto-allowed at first rearm) |
|---|---|---|---|
| 0x04000000 | DISP | – | yes |
| 0x00000100 | FIFO | `gk104_fifo_intr`, allowed in `nvkm_fifo_init` | no |
| 0x00000200 | FAULT | `gp100_fault_intr` | yes |
| 0x40000000 | PRIVRING | `gk104_privring_intr` | yes |
| 0x10000000 | BUS | `gf100_bus_intr` | yes |
| 0x08002000 | FB | `nvkm_fb_intr` (gp102 has no func; no-op) | yes |
| 0x02000000 | LTC | `gp100_ltc_intr` | yes |
| 0x01000000 | PMU | `nvkm_pmu_intr` (gp102: no func) | yes |
| 0x00200000 | GPIO, I2C | – | yes |
| 0x00100000 | TIMER | `nv04_timer_intr` | yes |
| 0x00040000 | THERM | – | yes |
| 0x00009000 | TOP devices with intr 12 or 15 (GR uses this, non-legacy) | engine | no |
| 0xffff6fff | TOP devices whose `intr` bit is in this mask (**CEs**, NVDEC, SEC2...) | `nvkm_engine_intr` → `gp100_ce_intr` | yes |

### 4.3 ISR protocol (`nvkm_intr`, `nvkm/core/intr.c:164-230`; rearm `:316-338`)

```
// at init (nvkm_intr_rearm):
for leaf in 0..2: wr(0x180+4*leaf, 0xffffffff); wr(0x160+4*leaf, mask[leaf])
// in the ISR:
wr(0x180, 0xffffffff); wr(0x184, 0xffffffff)     // unarm (gp100_mc_intr_unarm)
wr(0x88704, 0x00000000)                          // MSI rearm (gp100_pci_msi_rearm, pci/gp100.c:27-30)
s0 = rd(0x100); s1 = rd(0x104)
if s0 == 0 && s1 == 0: goto rearm
if rd(0x000000) == 0xffffffff: GPU fell off the bus
dispatch: for each handler whose (leaf, mask) intersects stat -> handler()
if nothing handled: mask[leaf] &= ~stat; wr(0x180+4*leaf, stat)   // storm protection
rearm: wr(0x160, mask[0]); wr(0x164, mask[1])
```
`0x88704` is the BAR0 mirror of PCI config (base 0x88000) + 0x704. Without this write after each MSI, no further MSIs
arrive.

Minimal enable mask for this goal: `mask[0] = 0x100 (FIFO) | 0x40000000 (PRIVRING) | 0x10000000 (BUS) |
BIT(ce.intr)`. Optionally add `0x02000000` (LTC) and `0x200` (FAULT). Keep `mask[1] = 0`, as nouveau does. Do not
enable PMU or THERM: nothing on our side handles them.

---

## 5. FB (gp102) and LTC (gp102)

### 5.1 FB oneinit / preinit (`nvkm/subdev/fb/base.c:106-136,225-229,272-298`; `gp102.c:36-67`; `gf100.c:45-89`)

1. Constructor: allocate one zeroed 4 KiB **sysmem** page, DMA-mapped below 2^40 ("sysmem flush page").
   `fb->page = NvFbBigPage option, else default_bigpage` = **0** for gp102. gp102 sets no `default_bigpage`, which
   means "per-instance big page size".
2. Preinit: `wr(0x100c10, flush_page_dma >> 8)` (`gf100_fb_sysmem_flush_page_init`, `gf100.c:81-87`).
3. `gp102_ram_new` (`ramgp102.c:12-31`): read the RAM type from VBIOS M0203 (informational); size from 0x100ce0;
   allocator range `[0x40000, size - 0x100000)`.
4. `gp102_fb_oneinit`: prepares the NVDEC "scrubber" firmware (used only when VPR is locked). Then `gf100_fb_oneinit`:
   `size = 1 << 17` (128 KiB) because `fb->page == 0`. It allocates **two** 128 KiB, 4 KiB-aligned, zeroed VRAM
   buffers: `mmu_rd` and `mmu_wr`.
5. VPR check (`gp102_fb_vpr_scrub_required`, `gp102.c:36-41`): `wr(0x100cd0, 2)`; locked if `rd(0x100cd0) & 0x10`.
   You already observed "not locked", so no scrubber is needed.

### 5.2 FB init (`nvkm_fb_init`, `nvkm/subdev/fb/base.c:190-222`), in order:

a. `gp100_ram_init` (`ramgp100.c:31-68`) parses the VBIOS rammap table, which needs the VBIOS init-script interpreter:
   ```
   data = rammap table; require hdr >= 0x15
   cnt = rd08(data+0x14); scripts = rd32(data+0x10)
   save = rd(0x9a065c) & 0xf0
   for i in 0..cnt: if i != save>>4: mask(0x9a065c, 0xf0, i<<4); run_vbios_init_script(rd32(scripts + 4*i))
   mask(0x9a065c, 0xf0, save)
   mask(0x9a0584, 0x11000000, 0)
   wr(0x10ecc0, 0xffffffff)
   mask(0x9a0160, 0x10, 0x10)
   ```
   This runs the memory-training scripts for the *other* rammap entries. **It can be skipped for this goal:** VRAM is
   already trained by devinit (verified through PRAMIN). Doing the three trailing writes without the scripts is not
   validated. Recommendation: skip the whole step at first, and revisit it if long-running memory traffic shows errors.
b. Tile regions: none on gp102.
c. `wr(0x100c10, flush_page_dma >> 8)` (again).
d. `gm200_fb_init` (`gm200.c:44-53`):
   ```
   wr(0x100cc8, mmu_wr_vram_addr >> 8)
   wr(0x100ccc, mmu_rd_vram_addr >> 8)
   mask(0x100cc4, 0x00060000, min(size_mmu_rd >> 16, 2) << 17)   // = 0x00040000 for 128 KiB
   ```
e. `gp100_fb_init_remapper` (`gp100.c:40-45`): `mask(0x100c14, 0x00040000, 0)`.
f. `gm200_fb_init_page` (`gm200.c:30-42`), `fb->page == 0`: `mask(0x100c80, 0x00001800, 0x00001800)`. This makes the
   MMU use the big page size from the instance block (bit 11 of 0x200, §6.4). **Required.**
g. `init_unkn`: none for gp102. (gp100 has one; gp102 does not.)

### 5.3 LTC (gp102 → gp100/gm107/gf100 helpers)

* Oneinit (`gp100_ltc_oneinit`, `ltc/gp100.c:42-49`): `ltc_nr = rd(0x12006c)`; `lts_nr = rd(0x17e280) >> 28`.
  Tag RAM is "TBD": **nouveau sets up no CBC on Pascal**.
* Init (`nvkm_ltc_init`, `ltc/base.c:95-110`) with `zbc_color = zbc_depth = 16`, so indices 1..15:
  ```
  for i in 1..=15: mask(0x17e338, 0xf, i); wr(0x17e33c,0); wr(0x17e340,0); wr(0x17e344,0); wr(0x17e348,0)
  for i in 1..=15: mask(0x17e338, 0xf, i); wr(0x17e34c,0); mask(0x17e338, 0xf, i); wr(0x17e204,0)
  gp100_ltc_init(): empty
  ```
  ZBC tables are used only by GR clears and can be skipped for the CE goal.
* Interrupt (`gp100_ltc_intr`, `ltc/gp100.c:27-39`): `m = rd(0x1c0)`. For each set bit c and each s < lts_nr:
  `r = 0x140400 + c*0x2000 + s*0x200`; `x = rd(r+0xc)`; log it; `wr(r+0xc, x)`.
* Flush/invalidate helpers (only gk20a instmem uses them): flush `wr(0x70010,1)`, then wait until `rd(0x70010)&3 == 0`.
  Invalidate `wr(0x70004,1)`, then wait until `rd(0x70004)&3 == 0` (`ltc/gf100.c:126-149`).
* **Compression:** `gp100_vmm_valid` maps any compressible kind to its uncompressed kind unless GSP-RM is in use
  (`vmmgp100.c:468-488`). Use kind 0x00 (pitch) everywhere. CBC can be skipped with no effect on correctness.

---

## 6. MMU / VMM (gp100, "VER2") — `nvkm/subdev/mmu/vmmgp100.c`, `vmmgf100.c`, `vmm.c`, `base.c`

### 6.1 Level layout (`gp100_vmm_desc_12/16`, `vmmgp100.c:403-420`; `nvkm_vmm_ctor`, `vmm.c:1108-1220`)

49-bit VA. nouveau descriptor order is from leaf to root:

| level | VA bits | index bits | entry size | table size | alignment | nouveau name |
|---|---|---|---|---|---|---|
| PD3 (root, PDB) | 48:47 | 2 | 8 B | **32 B** (4 entries) | 0x1000 | `PGD,2,8,0x1000,pd1` |
| PD2 | 46:38 | 9 | 8 B | 4 KiB | 0x1000 | `PGD,9,8,0x1000,pd1` |
| PD1 | 37:29 | 9 | 8 B | 4 KiB | 0x1000 | `PGD,9,8,0x1000,pd1` |
| PD0 | 28:21 | 8 | **16 B (dual)** | 4 KiB | 0x1000 | `PGD,8,16,0x1000,pd0` |
| SPT (4 KiB pages) | 20:12 | 9 | 8 B | 4 KiB | 0x1000 | `SPT,9,8,0x1000,spt` |
| LPT (64 KiB pages) | 20:16 | 5 | 8 B | 256 B | 0x100 | `LPT,5,8,0x100,lpt` |

* Page sizes (`gp100_vmm.page`, `vmmgp100.c:602-610`): 2^47/2^38/2^29 (sparse only), 2 MiB (PD0-as-PTE, VRAM),
  64 KiB (VRAM only), **4 KiB (VRAM and HOST)**. **System memory must use 4 KiB PTEs.**
* The PDB is allocated with `nvkm_mmu_ptc_get(mmu, 32, 0x1000, true)`, which takes 4 KiB of VRAM for a 32-byte table.
  Tables with alignment < 0x1000 (the LPT) are sub-allocated from a 4 KiB page (`nvkm_mmu_ptp_get`, `mmu/base.c:65-117`).
* Index arithmetic for VA v: `pd3 = (v>>47)&3`, `pd2 = (v>>38)&0x1ff`, `pd1 = (v>>29)&0x1ff`, `pd0 = (v>>21)&0xff`,
  `spt = (v>>12)&0x1ff`, `lpt = (v>>16)&0x1f`.

### 6.2 PDE format, PD1..PD3 (8 bytes) — `gp100_vmm_pde`, `vmmgp100.c:237-251`; `gp100_vmm_pd1_pde`, `:381-393`

| bits | field | nouveau value |
|---|---|---|
| 0 | IS_PTE | 0 |
| 2:1 | APERTURE: 0 = invalid, 1 = VRAM, 2 = SYS coherent, 3 = SYS non-coherent | VRAM → 1; HOST → 2; NCOH → 3 |
| 3 | VOL | 1 for HOST (coherent sysmem) only |
| 63:8 | address | `pt_addr >> 4`, i.e. bits 8+ = `pt_addr >> 12` |

`pde = (child_pa >> 4) | (1 << 1)` for a child table in VRAM. A zero entry is invalid.

### 6.3 PD0 dual PDE (16 bytes) — `gp100_vmm_pd0_pde`, `vmmgp100.c:254-268`

| qword | meaning | encoding |
|---|---|---|
| 0 (bytes 0-7) | **big-page** table pointer (LPT, 64 KiB pages) | same as §6.2: `(lpt_pa >> 4) | aper<<1 | vol<<3`; LPT is 256 B aligned, so the address field holds `lpt_pa>>8` at bit 4 |
| 1 (bytes 8-15) | **small-page** table pointer (SPT, 4 KiB pages) | `(spt_pa >> 4) | aper<<1 | vol<<3` |

nouveau writes both halves at once. An absent table encodes as 0 (aperture invalid). For 4 KiB-only mappings:
`qword0 = 0`, `qword1 = (spt_pa >> 4) | 2`.
Sparse PD0: `qword0 = BIT(3)` (VOL_BIG with invalid) (`:271-276`).

### 6.4 PTE format (8 bytes) — `gp100_vmm_valid`, `vmmgp100.c:423-497`; `gp100_vmm_pgt_pte/dma`, `:132-169`

| bits | field | nouveau usage |
|---|---|---|
| 0 | VALID | 1 |
| 2:1 | APERTURE (**PTE encoding**: 0 = VRAM, 1 = peer, 2 = SYS coherent, 3 = SYS non-coherent) | `gf100_vmm_aper`: VRAM 0, HOST 2, NCOH 3 (`vmmgf100.c:324-334`) |
| 3 | VOL | default `vol = (target == HOST)` |
| 4 | – | unused by nouveau (**[UNVERIFIED]** ENCRYPTED in NVIDIA ver2 docs) |
| 5 | PRIV | 0 by default |
| 6 | READ_ONLY | 0 |
| 7 | ATOMIC_DISABLE | 0 (set only by the pfn path) |
| 8.. | address = `phys >> 4` (4 KiB-aligned → bits 8+ = `phys >> 12`) | |
| 53:36 | COMPTAGLINE (GSP only) | 0 |
| 63:56 | KIND | 0x00 (pitch, uncompressed) |

The **PDE and PTE aperture encodings differ** (VRAM is 1 in a PDE, 0 in a PTE).

* VRAM 4 KiB PTE: `pte = (pa >> 4) | 0x1`; the next page adds `map->next = 0x100`.
* Coherent sysmem 4 KiB PTE: `pte = (dma >> 4) | 0x1 | (2<<1) | (1<<3) = (dma >> 4) | 0xD`.
* Invalid SPTE: 0. The SPT has no `.invalid` function, so nouveau zero-fills it (`vmm.c:440-455`).
* LPT "invalid" = `BIT(5)` (PRIV with VALID=0), which tells the MMU to *not* consult the SPTE. An LPTE of 0 means "fall
  through to the SPTE". When an LPT and an SPT cover the same range, LPTEs over valid SPTEs must be 0
  (`nvkm_vmm_ref_hwpt`, `vmm.c:435-506`; `gp100_vmm_lpt_invalid`, `vmmgp100.c:199-204`).
* Sparse PTE = `BIT(3)` (VOL with VALID=0) (`:179-184`).

### 6.5 Instance-block page-directory fields — `gp100_vmm_join`, `vmmgp100.c:583-591`; `gf100_vmm_join_`, `vmmgf100.c:342-366`

```
base  = BIT(10)            // VER2 page-table format
      | BIT(11)            // big page = 64 KiB
      (| BIT(4) | BIT(5)   // FAULT_REPLAY_TEX/GCC only if vmm->replay; nouveau's client VMM: no)
target: PD in VRAM -> |0 ;  HOST -> |2 | BIT(2)(VOL) ;  NCOH -> |3
base |= pdb_pa             // 4 KiB aligned
inst[0x200] = lo32(base);  inst[0x204] = hi32(base)
inst[0x208] = lo32(limit - 1); inst[0x20c] = hi32(limit - 1)
```
Values: for a VRAM PDB, `0x200 = pdb_lo | 0x00000C00`, `0x204 = pdb_hi`.
Limits: channel VMM (nouveau client VMM: `nvif_vmm_ctor(..., UNMANAGED, PAGE_SIZE, 0, ...)`, `nouveau_vmm.c:134`,
so start = 0x1000 and limit = 2^49) gives `0x208 = 0xffffffff`, `0x20c = 0x0001ffff`.
BAR2 (32 MiB) gives `0x208 = 0x01ffffff`, `0x20c = 0`. BAR1 (256 MiB) gives `0x208 = 0x0fffffff`, `0x20c = 0`.
Unjoin: zero 0x200..0x20f (`gf100_vmm_part`).

### 6.6 TLB invalidate — `gf100_vmm_invalidate`, `vmmgf100.c:188-221`; `gp100_vmm_flush/invalidate_pdb`, `vmmgp100.c:565-580`

```
fn invalidate(pdb_pa, pdb_target /*0 VRAM,2 SYS,3 NCOH*/, type):
  wait(rd(0x100c80) & 0x00ff0000 != 0, 2 s)            // free flush slots
  if !(type & 2 /*ALL_PDB*/):
     a = ((pdb_pa >> 12) << 4) | pdb_target
     wr(0x100cb8, lo32(a)); wr(0x100cec, hi32(a))      // gp100: hi half in 0x100cec
  wr(0x100cbc, 0x80000000 | type)
  wait(rd(0x100c80) & 0x00008000 != 0, 2 s)            // flush queued
type = PAGE_ALL(0x1) | (vmm used by BAR ? HUB_ONLY(0x4) : 0)
```
So BAR1/BAR2 VMMs use `0x100cbc = 0x80000005`, and a channel VMM uses `0x80000001`. nouveau issues this after every
batch of PTE/PDE writes (`nvkm_vmm_flush`, `vmm.c:127-136`). Other type bits seen in nouveau: 0x2 ALL_PDB,
0xb REPLAY_GLOBAL, 0x1b CANCEL_TARGETED (`vmmgp100.c:522-543`).

---

## 7. BAR1 / BAR2 (gm107_bar → gf100 helpers) — `nvkm/subdev/bar/gf100.c`, `gm107.c`, `g84.c`, `base.c`

### 7.1 What nouveau builds (`gf100_bar_oneinit_bar`, `gf100.c:84-121`; `gf100_bar_oneinit`, `:123-148`)

For each BAR (BAR2 first, then BAR1):
1. `inst` = 4 KiB of VRAM (not zeroed: `nvkm_memory_new(INST, 0x1000, 0, false)`).
2. `vmm` = `gp100_vmm` with `start = 0`, `limit = bar_len` (BAR2: PCI BAR3 length, 32 MiB; BAR1: PCI BAR1 length,
   256 MiB). This allocates only the PDB (32 B in a 4 KiB VRAM page). `engref[BAR]++` makes its flushes HUB_ONLY.
3. BAR2 only: `nvkm_vmm_boot` allocates **all** page tables for `[0, limit)` with 4 KiB pages (`vmm.c:1942-1958`).
   For 32 MiB that is PD3 → PD2[0] → PD1[0] → PD0[0..15] → 16 SPTs. Each SPT is then mapped into BAR2 itself
   (`nv50_instobj_boot`). These are CPU conveniences, not hardware requirements.
4. `join`: write inst[0x200..0x20c] as in §6.5 (VRAM PDB, VER2, 64 K big pages).
5. BAR2 only: mark oneinit done and call `nvkm_bar_bar2_init` (`base.c:82-91`):
   ```
   wr(0x1714, 0x80000000 | (bar2_inst_pa >> 12))      // gf100_bar_bar2_init (+0x40000000 if NvBar2Halve)
   wait((rd(0x1710) & 0x0000000c) == 0, 2 s)           // gm107_bar_bar2_wait
   ```
6. BAR subdev init (`nvkm_bar_init`, `base.c:110-119`):
   ```
   wr(0x1704, 0x80000000 | (bar1_inst_pa >> 12))      // gf100_bar_bar1_init
   wait((rd(0x1710) & 0x00000003) == 0, 2 s)           // gm107_bar_bar1_wait
   ```
   Register layout as nouveau uses it: bit 31 = valid, bits 27:0 = instance block address >> 12. The target field is
   left at 0 (VRAM). nouveau never sets bits 29:28.
7. Mapping memory into a BAR: `nvkm_vmm_get(vmm, 12, size)`, then 4 KiB PTEs as in §6.4. VRAM PTEs are
   `(pa>>4)|1`. Then flush with type 0x5. A CPU access at `BARn_phys + va` reaches `pa`.
8. BAR flush (`g84_bar_flush`, `bar/g84.c:29-40`): `wr(0x70000, 1)`, then `wait(!(rd(0x70000) & 2), 2 s)`. nouveau
   calls it after CPU writes to instmem objects through BAR2 (`nv50_instobj_release`). Use it after CPU writes through
   BAR1/BAR2 that the GPU must see: page tables, runlists, GPFIFO, push buffers.

### 7.2 Recommended minimal BAR1 VMM for this goal

* PDB (PD3), PD2, PD1, PD0 and one SPT in VRAM, all written through PRAMIN.
* Map the USERD block (§8.2) at BAR1 VA 0 (nouveau ends up with the same layout: USERD is the first BAR1
  allocation, and `nvkm_uchan_map` assumes BAR1 offset `chid*0x200`, `uchan.c:255-268`). Optionally map the push
  buffer / GPFIFO and the test source buffer.
* Program the inst block, `wr(0x1704, ...)`, wait, then invalidate (type 0x5).
* BAR2 can stay disabled for this milestone. PRAMIN covers all GPU-side structure writes.

---

## 8. FIFO (gp100 → gk104/gk110/gk208/gm107/gm200/gf100 helpers)

### 8.1 Function table (`gp100_fifo`, `nvkm/engine/fifo/gp100.c:114-136`)

`chid_nr = rd(0x2008)` (`gm200_fifo_chid_nr`), `runq_nr = rd(0x2004) & 0xff` (`gm200_fifo_runq_nr`),
`runl_ctor = gk104_fifo_runl_ctor`, `init = gk104_fifo_init`, `init_pbdmas = gk104_fifo_init_pbdmas`,
`intr = gk104_fifo_intr`, `intr_mmu_fault_unit = gp100_fifo_intr_mmu_fault_unit`, `nonstall = gf100_fifo_nonstall`,
`runl = gp100_runl`, `runq = gk208_runq`, `engn_ce = gk104_engn_ce`, `cgrp = gk110_cgrp (force)`, `chan = gm107_chan`.

### 8.2 FIFO oneinit (`nvkm_fifo_oneinit`, `nvkm/engine/fifo/base.c:241-325`)

1. Channel and TSG id allocators, each with `chid_nr` ids (`gk110_fifo_chid_ctor`). **PROBE** 0x2008.
2. One "runq" per PBDMA, `0 .. rd(0x2004)&0xff`. **PROBE**.
3. Runlists from TOP (`gk104_fifo_runl_ctor`, `gk104.c:756-799`). For each TOP device with `runlist >= 0`, create the
   runlist if needed. Its PBDMAs are those `p` with `rd(0x2390 + p*4) & BIT(runlist)` (`gk104_runq_runm`). Engines
   with `engine >= 0` are added; CE engines use `gk104_engn_ce`.
4. Register the FIFO handler on MC leaf 0 bit 8 (not yet allowed).
5. **USERD**: `userd.mem` = VRAM of `chid_nr * 0x200` bytes, zeroed. Map it into BAR1 with 4 KiB pages
   (`userd.bar1` = BAR1 VA, which in practice is 0).
6. Runlist buffer, allocated lazily on first update (`nv50_runl_alloc`, `nv50.c:254-282`): VRAM of
   `(cgid_nr + chid_nr) * 2 * 8` bytes. Each update writes the next 4 KiB-aligned segment (double buffering).

### 8.3 FIFO init (`nvkm_fifo_init`, `base.c:139-166`)

```
mask = (1 << runq_nr) - 1
wr(0x000204, mask)                         // PMC_ENABLE_PB (gk104_fifo_init_pbdmas, gk104.c:735-741)
mask(0x002a04, 0xbfffffff, 0xbfffffff)
for p in 0..runq_nr:                       // gk208_runq_init -> gk104_runq_init -> gf100_runq_init
  b = p * 0x2000
  mask(0x04013c + b, 0x10000100, 0)
  wr(0x040108 + b, 0xffffffff)            // PBDMA INTR_0 ack
  wr(0x04010c + b, 0xfffffeff)            // PBDMA INTR_0 enable (all but bit 8)
  wr(0x040148 + b, 0xffffffff)            // PBDMA INTR_1 (HCE) ack
  wr(0x04014c + b, 0xffffffff)            // HCE enable
  wr(0x04012c + b, 0x000f4240)            // gk208 addition (timeout = 1,000,000)
// runl->func->init: none for gp100
wr(0x002254, 0x10000000 | (userd_bar1_va >> 12))   // USERD BAR1 base, valid bit 28 (gk104_fifo_init, gk104.c:744-753)
wr(0x002100, 0xffffffff)                           // ack all PFIFO intr
wr(0x002140, 0x7fffffff)                           // enable all but bit 31 (non-stall)
MC: wr(0x160, 0x100)                               // nvkm_inth_allow(fifo)
```
Before this, FIFO has been reset through PMC bit 8 (§4.1) and 0x200 = 0xffffffff.

### 8.4 PFIFO interrupt (`gk104_fifo_intr`, `gk104.c:652-732`)

`stat = rd(0x2100) & rd(0x2140)`; handle and ack each bit by writing it back to 0x2100:

| bit | name | details / ack |
|---|---|---|
| 0x00000001 | BIND_ERROR | code `rd(0x252c)&0xff`: 1 BIND_NOT_UNBOUND, 2 SNOOP_WITHOUT_BAR1, 3 UNBIND_WHILE_RUNNING, 5 INVALID_RUNLIST, 6 INVALID_CTX_TGT, 0xb UNBIND_WHILE_PARKED |
| 0x00000010 | PIO_ERROR | ack |
| 0x00000100 | SCHED_ERROR | code `rd(0x254c)&0xff` (0x0a = CTXSW_TIMEOUT) |
| 0x00010000 | CHSW_ERROR | `rd(0x256c)`, write the value back to 0x256c |
| 0x00800000 | FB_FLUSH_TIMEOUT | ack |
| 0x01000000 | LB_ERROR | ack |
| 0x08000000 | DROPPED_MMU_FAULT | `rd(0x259c)` |
| 0x10000000 | MMU_FAULT | `m = rd(0x259c)`. For each unit u: `inst=rd(0x2800+u*16)<<12`, `va=rd(0x2808..)<<32|rd(0x2804..)`, `t=rd(0x280c..)`: gpc=(t>>24)&0x1f, hub=(t>>20)&1, access=(t>>16)&7, client=(t>>8)&0x7f, reason=t&0x1f (0 PDE, 1 PDE_SIZE, 2 PTE, 3 VA_LIMIT, 4 UNBOUND_INST, 5 PRIV, 6 RO, 7 WO, 8 PITCH_MASK, 9 WORK_CREATION, 0xa UNSUPPORTED_APERTURE, 0xb COMPRESSION, 0xc UNSUPPORTED_KIND, 0xd REGION, 0xe BOTH_PTES_VALID). Ack with `wr(0x259c, BIT(u))`. Unit ids: 4 BAR1, 5 BAR2, 6.. HOSTn, 0x1f PHYSICAL; CE units come from TOP `fault` (`gp100.c:90-112`, `gk104.c:503-522`). |
| 0x20000000 | PBDMA_INTR | `m = rd(0x25a0)`; for each PBDMA p: INTR_0 `s = rd(0x40108+b) & rd(0x4010c+b)`, method addr `rd(0x400c0+b)` (subc = bits 18:16, mthd = bits 13:2), data `rd(0x400c4+b)`, chid `rd(0x40120+b)&0xfff`; then `wr(0x400c0+b, 0x80600008)`; `wr(0x40108+b, s)`. INTR_1: `s = rd(0x40148+b) & rd(0x4014c+b)`; `wr(0x40148+b, s)`. Finally `wr(0x25a0, BIT(p))` (`gf100.c:310-351`, `gk104.c:307-332`, `gf100.c:733-748`) |
| 0x40000000 | RUNLIST_EVENT | `m = rd(0x2a00)`; `wr(0x2a00, BIT(runl))` for each. **Fires after every runlist submit. Handle it.** |
| 0x80000000 | CHANNEL_INTR = non-stall | `wr(0x2100, 0x80000000)`; signal the non-stall event (§10) |
| other | – | `mask(0x2140, stat, 0)`; `wr(0x2100, stat)` |

PBDMA INTR_0 bit names (`gk104.c:335-367`): 0x1 MEMREQ, 0x2000 GPFIFO, 0x4000 GPPTR, 0x8000 GPENTRY, 0x20000 PBPTR,
0x40000 PBENTRY, 0x200000 METHOD, 0x800000 DEVICE, 0x2000000 SEMAPHORE, 0x4000000 ACQUIRE, 0x8000000 PRI,
0x40000000 PBSEG, 0x80000000 SIGNATURE (RAMFC 0x10 ≠ 0xface).

### 8.5 Channel object creation (`nvkm_chan_new_`, `chan.c:345-482`, called by `nvkm_uchan_new`, `uchan.c:330-418`)

nouveau's CE channel arguments (`nouveau_channel_ctor`, `nouveau_chan.c:255-353`):
`runlist = ffs(runm_ce)-1`, `runq = 0`, `priv = true` (kernel channel, `nouveau_drm.c:352`), `devm = BIT(0)`,
`vmm = client VMM`, `offset = push_va + 0x10000` (GPFIFO VA), `length = 0x2000` (1024 entries). The push buffer is
`push_va .. +0x10000`, in **sysmem** (GART|COHERENT) unless `nouveau_vram_pushbuf=1`.

Steps:
1. TSG: `cgrp.id = cgid_alloc()`, `hw = true` (`nvkm_cgrp_new`, `cgrp.c:222-255`).
2. Instance block: 4 KiB, 4 KiB-aligned, zeroed, VRAM (`gf100_chan_inst = {0x1000, zero, vmm}`, `gf100.c:142-146`).
3. Join the VMM: inst[0x200..0x20c] (§6.5).
4. `chid = chid_alloc()`. If the TSG id is unset, `cgrp.id = chid`.
   `userd = userd.mem + chid*0x200` (`gk104_chan_userd = {BAR1, 0x200}`, `gk104.c:115-119`).
5. USERD clear (`gf100_chan_userd_clear`, `gf100.c:118-132`): zero userd+{0x40,0x44,0x48,0x4c,0x50,0x58,0x5c,0x60,0x88,0x8c}.
6. RAMFC (`gk104_chan_ramfc_write`, `gk104.c:82-105`), with `limit2 = ilog2(length/8)` (= 10 for 0x2000):

| inst offset | value | meaning (descriptive) |
|---|---|---|
| 0x08 | `lo32(userd_pa)` | USERD address; low bits = target (0 = VRAM) |
| 0x0c | `hi32(userd_pa)` | |
| 0x10 | `0x0000face` | signature |
| 0x30 | `0xfffff902` | |
| 0x48 | `lo32(gpfifo_va)` | GP_BASE |
| 0x4c | `hi32(gpfifo_va) | (limit2 << 16)` | GP_BASE_HI + log2(entries) |
| 0x84 | `0x20400000` | |
| 0x94 | `0x30000000 | devm` | devm = 1 in nouveau's DRM path → 0x30000001 (nvkm max 0xfff) |
| 0x9c | `0x00000100` | |
| 0xac | `0x0000001f` | |
| 0xb8 | `0xf8000000` | |
| 0xe4 | `priv ? 0x20 : 0` | privileged channel (nouveau CE channel: 0x20) |
| 0xe8 | `chid` | |
| 0xf8 | `0x10003080` | comment in source: "0x002310" |
| 0xfc | `0x10000010` | comment in source: "0x002350" |

   Everything else in the 4 KiB is 0. **No CE context pointer** (CE has no `.bind`). GR would use 0x210/0x214
   (`gk104_ectx_bind`, `gk104.c:134-175`), which we do not touch.

### 8.6 Bind, enable, runlist insert (`nvkm_uchan_init`, `uchan.c:286-299`)

```
wr(0x800000 + chid*8, 0x80000000 | (inst_pa >> 12))   // gk104_chan_bind_inst (gm107_chan.bind); no runlist field on gm107+
mask(0x800004 + chid*8, 0x400, 0x400)                 // gk104_chan_start: ENABLE_SET (chan->blocked 1 -> 0)
runlist update + commit + wait                          // nvkm_chan_insert -> nvkm_runl_update_locked(runl, wait=true)
```
CCSR bits nouveau uses: 0x800000 bit 31 = bind/valid and bits 27:0 = inst>>12. 0x800004 bit 10 = enable set,
bit 11 = enable clear (`gk104_chan_stop`).
**[UNVERIFIED]** 0x800000 bits 29:28 = instance target (0 VRAM, 2 sys coherent, 3 noncoherent). 0x800004:
bit 0 = enabled (RO), bit 1 = NEXT, bits 27:24 = status, bit 22 = PBDMA_FAULTED, bit 23 = ENG_FAULTED, bit 28 = BUSY.

### 8.7 Runlist format and submit (gp100) — `nv50_runl_update`, `nv50.c:285-326`; `gk110_runl_insert_cgrp`, `gk110.c:72-77`; `gp100_runl_insert_chan`, `gp100.c:33-37`; `gk104_runl_commit`, `gk104.c:430-449`

Entries are 8 bytes. For each TSG: a TSG header, then its channels.

| entry | word 0 | word 1 |
|---|---|---|
| TSG header | `(chan_nr << 26) | (128 << 18) | (3 << 14) | 0x2000 | cgid`: TSG length, timeslice timeout 128, timeslice scale 3, TYPE = TSG (bit 13), id | `0` |
| channel | `chid | (runq << 14)` (TYPE = CHANNEL, bit 13 = 0; bit 14 = runqueue selector) | `inst_pa >> 12` |

Example for one TSG (cgid 0) with chid 0, runq 0: `{0x0600E000, 0x00000000}, {0x00000000, inst_pa>>12}`, count = 2.

Submit:
```
wr(0x002270, (target << 28) | (rl_pa >> 12))   // target: 0 = VRAM, 3 = NCOH (nouveau supports only these)
wr(0x002274, (runlist_id << 20) | count)
wait(!(rd(0x002284 + runlist_id*8) & 0x00100000), 10 s)   // gk104_runl_pending; nouveau's chan timeout is 10000 ms
```
The submit also raises PFIFO_INTR bit 30 (RUNLIST_EVENT); ack it through 0x2a00.
Scheduling: nouveau never enables scheduling explicitly. `0x2630` bit `runlist` = "blocked" (`gk104_runl_block/allow`,
`gk104.c:410-420`); it is used only around engine-context binds and stays 0. Verify it reads 0.
Preempt (teardown): `wr(0x2634, 0x01000000 | cgid)` (TSG, `gk110_cgrp_preempt`), then wait until
`!(rd(0x2634) & 0x00100000)` (`gf100_runl_preempt_pending`).
Engine status for debugging: `rd(0x2640 + engine_id*8)` (busy bit 31, faulted 30, next TSG 28, next id 27:16,
ctxsw 15, save 14, load 13, prev TSG 12, prev id 11:0) (`gk104_engn_status`, `gk104.c:204-242`).

### 8.8 USERD layout and doorbell (Nvc06fControl, `clc06f.h:47-63`; `nvif/chan506f.c:8-55`)

| USERD offset | field |
|---|---|
| 0x40 / 0x44 / 0x48 / 0x4c | Put / Get / Reference / PutHi (legacy DMA mode) |
| 0x58 / 0x5c | TopLevelGet / TopLevelGetHi (bit 31 of Hi = valid; nouveau reads it to track push GET) |
| 0x60 | GetHi |
| **0x88** | **GP_GET** (read by CPU) |
| **0x8c** | **GP_PUT** (written by CPU) |

Kick (`nvif_chan506f_gpfifo_kick`): `wmb(); USERD[0x8c] = new_put_index` (an entry index mod 1024, not a byte
offset). The write goes through BAR1 at `BAR1_phys + userd_bar1_va + chid*0x200 + 0x8c`. On Pascal there is no
doorbell register (the usermode doorbell 0xc361 is Volta+). Host learns about the new GP_PUT through BAR1 snooping,
hence 0x2254.

---

## 9. CE object, push buffer encoding and the test sequence

### 9.1 Engine side

* `gp102_ce` (`nvkm/engine/ce/gp102.c:30-37`): sclass `{PASCAL_DMA_COPY_B 0xc1b5, PASCAL_DMA_COPY_A 0xc0b5}`; no
  init/oneinit/preinit. On a Pascal host there is no RAMHT and no context to bind: creating the object is a software-only
  step in nouveau. The hardware side is only the SET_OBJECT method in the push buffer.
* nouveau picks COPY with `{"COPY", engine 4, 0xc1b5, nve0_bo_move_copy, nve0_bo_move_init}` (`nouveau_bo.c:1015`).
  The object handle is `0xc1b5 | (4 << 16)`. `nve0_bo_move_init` pushes `SET_OBJECT(subc 4) = handle & 0xffff`
  (`nouveau_boa0b5.c:79-90`). Subchannel 4 is `PUSH906F_SUBC_NVA0B5` (`include/nvif/push906f.h:18-20`).
* CE interrupts (`gp100_ce_intr`, `ce/gp100.c:60-90`): `b = ce_inst * 0x80`; `m = rd(0x10440c+b)`;
  `s = rd(0x104410+b) & m`. Bit 0 = BLOCKPIPE, bit 1 = NONBLOCKPIPE, bit 2 = LAUNCHERR (`rd(0x104418+b) & 0xf`: 1 LAYER,
  2 INVALID_ALIGNMENT, 3 RECT_OOB, 4/5 SRC_LINE_EXCEEDS_(NEG_)PITCH, 6/7 DST..., 8 BAD_SRC_PIXEL_COMP_REF, 9 INVALID_VALUE,
  0xa UNUSED_FIELD, 0xb INVALID_OPERATION, 0xc NO_RESOURCES, 0xd INVALID_CONFIG). Ack with `wr(0x104410+b, bits)`.

### 9.2 Method header encoding (Kepler+ host, `clc06f.h:231-305`; nouveau `PUSH_HDR`, `include/nvif/push906f.h:22-48`)

```
hdr = (mthd >> 2) & 0xfff        // bits 11:0 (method dword address)
    | (subc & 7)   << 13         // bits 15:13
    | (count/imm)  << 16         // bits 28:16 (count, or 13-bit immediate data)
    | sec_op       << 29         // bits 31:29
sec_op: 1 = INC_METHOD (incrementing), 3 = NON_INC_METHOD, 4 = IMMD_DATA_METHOD (data in 28:16, no payload), 5 = ONE_INC
```
Immediate data is limited to 13 bits (0..0x1fff). Any larger value needs an INC header with count 1.

### 9.3 GPFIFO entry (`clc06f.h:207-228`; `nvif_chan506f_gpfifo_push`, `chan506f.c:15-30`)

```
e0 = lo32(pb_va)                      // bits 31:2 = GET (dword aligned); bit 0 = FETCH conditional (0)
e1 = (hi32(pb_va) & 0xff)             // GET_HI
   | (0 << 9)                         // LEVEL: 0 main, 1 subroutine
   | (ndwords << 10)                  // LENGTH in dwords, bits 30:10
   | (no_prefetch ? 1<<31 : 0)        // nouveau sets bit 31 only for no_prefetch (clc06f calls it SYNC_WAIT)
```
GPFIFO entry i is at `gpfifo_va + 8*i`. The ring has `2^limit2` entries.

nouveau's kernel channels also append a "post" before every kick (`nvif_chan906f_gpfifo_post`, `chan906f.c:20-52`):
a host SEMAPHORE release (WFI disabled, 16 bytes) of `((gp_put+1) << 15) | pb_dword_offset` to a sysmem page. It uses
this to track progress. The test below uses the same mechanism as an explicit fence (`nvc0_fence_emit32`, `nvc0_fence.c:35-55`).

### 9.4 Exact push buffer for "VRAM → sysmem copy, host semaphore release, non-stall IRQ"

Assumptions: channel VMM maps `SRC_VA` (VRAM, kind 0, `(pa>>4)|1` PTEs), `DST_VA` and `SEM_VA` (coherent sysmem,
`(dma>>4)|0xD` PTEs, SEM_VA 16-byte aligned), and the push buffer + GPFIFO. `LEN` < 2^32 bytes. Subchannel 4 = copy,
subchannel 0 = host.

| # | dword | meaning |
|---|---|---|
| 0 | `0x20018000` | INC, subc 4, mthd 0x0000 (SET_OBJECT), count 1 |
| 1 | `0x0000C1B5` | NVC06F_SET_OBJECT: class 0xC1B5 (engine field 20:16 = 0) |
| 2 | `0x20088100` | INC, subc 4, mthd 0x0400 (OFFSET_IN_UPPER), count 8 |
| 3 | `hi32(SRC_VA) & 0x1ffff` | OFFSET_IN_UPPER (0x400) |
| 4 | `lo32(SRC_VA)` | OFFSET_IN_LOWER (0x404) |
| 5 | `hi32(DST_VA) & 0x1ffff` | OFFSET_OUT_UPPER (0x408) |
| 6 | `lo32(DST_VA)` | OFFSET_OUT_LOWER (0x40c) |
| 7 | `LEN` | PITCH_IN (0x410) (unused for one line) |
| 8 | `LEN` | PITCH_OUT (0x414) |
| 9 | `LEN` | LINE_LENGTH_IN (0x418), bytes |
| 10 | `1` | LINE_COUNT (0x41c) |
| 11 | `0x818680C0` | IMMD, subc 4, mthd 0x300 LAUNCH_DMA, data 0x186 = NON_PIPELINED(2) \| FLUSH_ENABLE(1<<2) \| SRC_PITCH(1<<7) \| DST_PITCH(1<<8); MULTI_LINE=0, VIRTUAL src/dst, no CE semaphore, no CE interrupt |
| 12 | `0x20050004` | INC, subc 0, mthd 0x0010 (SEMAPHOREA), count 5 |
| 13 | `hi32(SEM_VA) & 0xff` | SEMAPHOREA.OFFSET_UPPER (0x10) |
| 14 | `lo32(SEM_VA)` | SEMAPHOREB (0x14), bits 1:0 must be 0 |
| 15 | `PAYLOAD` | SEMAPHOREC (0x18) |
| 16 | `0x00000002` | SEMAPHORED (0x1c): OPERATION=RELEASE(2), RELEASE_WFI=EN(bit 20 = 0), RELEASE_SIZE=16BYTE(bit 24 = 0) |
| 17 | `0x00000000` | NON_STALL_INTERRUPT (0x20) |

Total 18 dwords. GPFIFO entry: `e0 = lo32(PB_VA)`, `e1 = (hi32(PB_VA)&0xff) | (18 << 10)`.
nouveau's own form is `nve0_bo_move_copy` (`nouveau_boa0b5.c:38-76`): `PITCH_IN = PITCH_OUT = LINE_LENGTH_IN = 4096`,
`LINE_COUNT = npages`, LAUNCH_DMA data `0x386` (MULTI_LINE=1), header `0x838680C0`.
The host release with WFI enabled waits for the CE to go idle before writing the semaphore. CE FLUSH_ENABLE makes the
copied data visible first. With 16BYTE size the host writes the payload at +0 and a 64-bit timestamp at +8. A 4-byte
release uses D = `0x01000002`.

Variants:
* CE-side semaphore with a non-blocking CE interrupt (not used by nouveau): `0x20038090`, `hi32(S)&0x1ffff`,
  `lo32(S)`, `payload` (SET_SEMAPHORE_A/B/PAYLOAD 0x240..0x248). Then LAUNCH_DMA data
  `0x186 | (1<<3) /*ONE_WORD*/ | (2<<5) /*NON_BLOCKING*/ = 0x1CE` → `0x81CE80C0`. The CE non-blocking interrupt is
  reported in the CE's own intr registers (0x104410 bit 1) and in PMC leaf 1 at the CE's TOP intr bit
  (**[UNVERIFIED]** the routing). nouveau does not use this path.
* Physical addressing (bypasses the channel page tables for data; the push buffer fetch still uses the channel VMM):
  `0x20028098`, `0x0` (SET_SRC_PHYS_MODE 0x260 = LOCAL_FB), `0x1` (SET_DST_PHYS_MODE 0x264 = COHERENT_SYSMEM). Then
  OFFSET_* = physical / bus addresses, and LAUNCH_DMA = `0x186 | (1<<12) | (1<<13) = 0x3186`. **This exceeds 13 bits**,
  so use `0x200180C0`, `0x00003186` instead of an immediate.
* Host SEMAPHORE without the IRQ: count 4 (`0x20040004`). The IRQ alone: `0x20010008`, `0x00000000`.

### 9.5 Submission and completion check

```
write push dwords at PB (through BAR1, or directly in sysmem); write GPFIFO[put] = {e0, e1}
if written through BAR1: wr(0x70000,1); wait(!(rd(0x70000)&2))      // bar flush (g84_bar_flush)
wmb(); USERD[0x8c] = (put + 1) & 1023                                // through BAR1
poll: *(u32*)SEM_cpu == PAYLOAD ; USERD[0x88] (GP_GET) == put+1
expect: PFIFO_INTR bit 31 -> MSI -> PMC 0x100 bit 8 (if 0x2140 bit 31 enabled, §10)
on hang: rd(0x2640 + ce_engine*8), PBDMA regs 0x40000+p*0x2000 (0x400c0/0x400c4/0x40108/0x40120),
         0x2100, 0x259c/0x2800.., CE 0x104410+inst*0x80, privring 0x120058/0x12005c, bus 0x1100/0x9084/0x9088
```

---

## 10. Non-stall interrupt

**nouveau's mechanism on GP108:**
1. Enable: when a fence waiter subscribes, `gf100_fifo_nonstall_allow` runs `mask(0x2140, 0x80000000, 0x80000000)`
   (`nvkm/engine/fifo/gf100.c:440-448`). Block is the reverse (`:451-459`). For bring-up, set it once after FIFO init.
2. Source: the host method NON_STALL_INTERRUPT (0x20) sets PFIFO_INTR_0 bit 31 (CHANNEL_INTR).
3. Delivery: with 0x2140 bit 31 set, the interrupt reaches PMC_INTR(0) (0x100) bit 8 (FIFO), which is enabled in 0x160.
   This is the **stall** tree. nouveau leaves leaf 1 (0x104/0x164) with mask 0.
4. ISR: the standard MC sequence (§4.3). In `gk104_fifo_intr`: `if (stat & 0x80000000) { wr(0x2100, 0x80000000);
   nvkm_event_ntfy(nonstall) }` (`gk104.c:717-721`). No per-channel ack exists. The waiter then reads the semaphore
   (`nv84_fence_read`) to find which fence completed.

**[UNVERIFIED] alternative (RM/nvgpu style):** PFIFO has a second enable register, believed to be 0x2528
(`fifo_intr_en_1`), which routes CHANNEL_INTR to PMC_INTR(1) (0x104) bit 8, enabled with 0x164. Engine non-stall
interrupts (CE NON_BLOCKING, GR) also arrive on leaf 1 at their TOP intr bits. Not used by nouveau. Implement nouveau's
path first.

---

## 11. Things you might skip: consequences

| item | nouveau on GP108 | skip for this goal? |
|---|---|---|
| PTIMER divider | not programmed (gk20a timer has no init) | **skip**. The VBIOS sets it; time is in ns. Optionally write 0x9410/0x9400 = current ns. |
| VBIOS rammap scripts (`gp100_ram_init`) | runs them | **skip at first**; needs the init-script interpreter. Risk: alternate memory configs not trained; plain devinit VRAM works. |
| sysmem flush page 0x100c10 | set at preinit and init | **do not skip**. Needed for L2 → sysmem flush semantics. Cheap. |
| MMU debug buffers 0x100cc8/ccc/cc4 | set | recommended (2 × 128 KiB VRAM) |
| remapper 0x100c14 bit 18 | cleared | do it (one write) |
| big-page select 0x100c80 \|= 0x1800 | set | **required**, because the instance blocks select 64 K big pages |
| LTC CBC / tag RAM | not done ("TBD") | **skip** (uncompressed kinds only) |
| LTC ZBC tables | cleared | skip (GR only) |
| ZCULL | GR only | skip |
| fault buffer (0x2a70/0x2a74) | allocated, enabled only by SVM users | **skip**. Faults are still reported through PFIFO bit 28 / 0x2800. |
| PMU firmware | `gm200_pmu_nofw`, none | skip. Leave PRE_OS running (it handles fans); nouveau does not reset the PMU (noauto). |
| ACR / SEC2 / GR / FECS | needed for GR only | skip |
| BAR2 | used for CPU access to instmem | optional; PRAMIN is enough |
| BAR1 | USERD snooping (0x2254), GP_PUT writes | **required** (otherwise BIND_ERROR SNOOP_WITHOUT_BAR1 is likely) |
| PRIVRING init | gm200 has none | nothing to do; handle its intr |
| DMA objects (gf119) | not used by GPFIFO channels on Fermi+ | skip |
| PBDMA init (0x204, 0x40108.., 0x2a04) | done | do it |
| TSG wrapping | forced | do it (runlist TSG header) |
| CE reset via PMC | done in the init-time fini pass | do it (pulse the TOP reset bit, then 0x200 = 0xffffffff) |
| `nvkm_lockvgac`, DISP | display | skip (headless) |

---

## 12. Worked memory plan (example, all VRAM addresses within `[0x40000, 2 GiB - 1 MiB)`)

| object | size | align | notes |
|---|---|---|---|
| MMU dbg rd, wr | 2 × 128 KiB | 4 KiB | 0x100ccc / 0x100cc8 |
| BAR1 inst | 4 KiB | 4 KiB | 0x1704 |
| BAR1 PD3/PD2/PD1/PD0 + 1 SPT | 5 × 4 KiB | 4 KiB | VA 0..2 MiB mapped |
| USERD | `chid_nr * 512` | 4 KiB | BAR1 VA 0; 0x2254 = 0x10000000 |
| runlist | `(2*chid_nr) * 16` | 4 KiB | 0x2270 |
| chan inst | 4 KiB | 4 KiB | 0x800000+chid*8 and runlist word 1 |
| chan PD3/PD2/PD1/PD0 + SPT(s) | 4 KiB each | 4 KiB | inst 0x200..0x20c |
| SRC buffer | LEN | 4 KiB | pattern written through PRAMIN |
| push buffer + GPFIFO | 64 KiB + 8 KiB | 4 KiB | in sysmem (nouveau default) or VRAM through BAR1 |
| sysmem: DST, SEM, flush page | – | 4 KiB | bus addresses from IODMACommand (< 2^40 for the flush page, < 2^47 otherwise) |

Channel VA example: put PB at VA 0x200000, GPFIFO at 0x210000, SRC at 0x220000, DST at 0x240000, SEM at 0x260000.
All of these fall in PD3[0]/PD2[0]/PD1[0]/PD0[1] and one SPT (indices `(va>>12)&0x1ff`). The PD0 entry is
`{qword0 = 0, qword1 = (spt_pa>>4)|2}`. The PD1/PD2/PD3 entries are `(child_pa>>4)|2`. Inst: `0x200 = pd3_lo|0xC00`,
`0x204 = pd3_hi`, `0x208 = 0xffffffff`, `0x20c = 0x1ffff`. After writing, invalidate with
`0x100cb8 = (pd3_pa>>12)<<4`, `0x100cec = 0`, `0x100cbc = 0x80000001`.

---

## 13. Open questions / uncertainties

1. **TOP contents for GP108** (CE count, LCE types, runlists, reset and intr bits, `chid_nr` in 0x2008, PBDMA count in
   0x2004, PBDMA→runlist map in 0x2390+) are not in the source. Probe them and record the dump in the next run.
2. **Skipping `gp100_ram_init`** has not been checked against hardware. nouveau always runs it. If the trailing writes
   (0x9a0584, 0x10ecc0, 0x9a0160) turn out to matter for host/CE memory traffic, the VBIOS init interpreter is needed.
3. The CCSR status bits, PTE bit 4, the 0x2528 non-stall routing and the CE non-blocking interrupt routing are marked
   [UNVERIFIED]. They do not come from nouveau. nouveau's path does not depend on them.
4. PTE/PDE `VOL` for page tables placed in sysmem: nouveau sets VOL for HOST page tables (§6.2). The plan keeps all
   page tables in VRAM, which avoids the question.
5. BAR1 USERD snooping: nouveau's design assumes the USERD BAR1 mapping is at VA 0 (`nvkm_uchan_map` ignores
   `userd.bar1->addr`). Keep VA 0 to match.
6. Under the QEMU/VFIO lab setup, sysmem "bus addresses" are guest IOVAs translated by the host IOMMU. Coherent (snooped)
   aperture 2 is what nouveau uses for GART on x86. Keep it, and set VOL=1 on sysmem PTEs.
