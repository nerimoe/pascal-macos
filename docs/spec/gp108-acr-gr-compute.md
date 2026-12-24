# GP108 (NV138, GeForce MX250): ACR → SEC2 → GR (FECS/GPCCS) → PASCAL_COMPUTE_B launch

Implementation spec for the Rust re-implementation. It follows nouveau's exact code path for
chipset 0x138 (Linux 7.3-rc7, `drivers/gpu/drm/nouveau`, abbreviated `nv/` below) and Mesa
commit 17ca6174 (NVK + NAK + nvidia-headers, abbreviated `mesa/`).

Citations use `file:line` relative to `nv/nvkm/` unless stated otherwise (`nv/include/...` for
headers). Every register address is a BAR0 offset. Falcon-relative offsets are written
`F+0xNNN` (F = falcon base).

---------------------------------------------------------------------------------------------

## 0. Scope, preconditions, conventions

### 0.1 What another spec already provides (assumed working)
- MC/PMC enable/reset of units via TOP-provided reset bits, TOP device-info parsing (falcon
  base addresses, runlist ids, interrupt bits).
- FB/LTC/MMU init (incl. `0x100c80`, `0x100cc4/0x100cc8/0x100ccc` MMU debug buffers that GR
  copies, see §6.2 step 2), gp100 4-level VMM, BAR1/BAR2.
- VRAM allocator, GPU VA allocator + mapper (gp100 PTE; needs a **PRIV** bit, PTE bit 5,
  `subdev/mmu/vmmgp100.c:493`), sysmem DMA buffers with GPU-visible bus addresses.
- Instance blocks with a joined VMM (PDB written), FIFO/runlist/RAMFC/USERD, a working
  PASCAL_CHANNEL_GPFIFO_A (0xC06F) channel.
- BAR0 read/write, falcon IMEM/DMEM PIO.

### 0.2 Additional preconditions introduced here
1. **VPR must be unlocked** before ACR. nouveau runs `nvdec/scrubber.bin` during preinit if
   `wr32(0x100cd0, 2); rd32(0x100cd0) & 0x10` is set (`subdev/fb/gp102.c:36-41`,
   `subdev/fb/base.c:138-175`, called from `engine/device/base.c:3024`). See §2.6. On a cold
   boot after VBIOS POST this bit is usually clear; check it and fail loudly if set.
2. **The compute channel must be on the GR runlist** (the runlist whose TOP entry contains the
   GR engine, engine type 0). The copy-engine channel from the other spec is not usable for GR
   unless it is on that runlist.
3. **WPR is one-shot**. Once the ACR HS ucode has locked the WPR region it stays locked until
   the GPU is reset (nouveau undoes it with the `unload` HS ucode on the PMU at fini, §4.9). For
   lab iteration: function-level/secondary-bus reset of the GPU between attempts.

### 0.3 Chip facts used for worked examples
nouveau binds GP108 to `gp107_gr` (`engine/gr/gp108.c:89`), whose litter values are
`gpc_nr=2, tpc_nr=3, ppc_nr=1` (`engine/gr/gp107.c:53-55`). The MX250 (10de:1d13) is a full
GP108: **1 GPC, 3 TPC, 1 PPC (TPC mask 0x7), 3 SMs**. All "GP108 value" columns below assume
`rd32(0x409604)&0x1f == 1`, `rd32(0x502608) == 3`, `rd32(0x500c30) == 0x7`. **Always compute
from the probed values**; the formulas are given.

### 0.4 Unit macros (`engine/gr/gf100.h:36-45`)
```
GPC_MAX=32  TPC_MAX_PER_GPC=8
ROP_BCAST(r)     = 0x408800 + r
ROP_UNIT(u,r)    = 0x410000 + u*0x400 + r
GPC_BCAST(r)     = 0x418000 + r
GPC_UNIT(g,r)    = 0x500000 + g*0x8000 + r
PPC_UNIT(g,p,r)  = 0x503000 + g*0x8000 + p*0x200 + r
TPC_UNIT(g,t,r)  = 0x504000 + g*0x8000 + t*0x800 + r
```

---------------------------------------------------------------------------------------------

## 1. Bring-up order (nouveau order, flattened)

```
preinit:  devinit → TOP parse → [VPR scrub if locked]                     (§2.6)
ACR oneinit (once):                                                       (§4)
   load HS fw (acr/bl + acr/ucode_load [+ unload pair]); LS fw lists registered by
   GR ctor (FECS, GPCCS) and SEC2 ctor (SEC2); build WPR image in "shadow" half of a
   VRAM buffer; ACR instance block + VMM; map HS image into ACR VMM
ACR init:                                                                 (§4.6-4.8)
   boot HS "load" on SEC2 falcon (DMA via ACR inst block) → mbox0==0
   verify WPR registers 0x100cd4 → SEC2 engine init → start SEC2 LS RTOS  (§5.1)
   wait for SEC2 init message, set up cmdq/msgq                           (§5.2)
GR oneinit: probe GPC/TPC/PPC, alloc pagepool/bundle/attrib, tiles, SM ids (§6.1)
GR init:  NvGrResetWar (0x138) → gf100_gr_init (sw_nonctx, exceptions...)  (§6.2)
          → SEC2 ACR_CMD_BOOTSTRAP_FALCON(FECS), (GPCCS)                   (§5.3)
          → start FECS/GPCCS, wait 0x409800 bit0, query ctx sizes          (§6.3)
first GR channel context:                                                 (§6.5-6.6)
          golden context generation (once) → per-channel ctx image copy
          + mmio list → write inst+0x210/0x214
compute:  SET_OBJECT 0xC1C0, state, QMD, SEND_PCAS, WFI, semaphore         (§7)
```

---------------------------------------------------------------------------------------------

## 2. Firmware

### 2.1 Files loaded for gp108 (all `nvidia/gp108/...`, `.zst` on the lab host)

Name resolution: `nvkm_firmware_get()` → `nvidia/<chip>/<name>.bin` for ver 0, `-<ver>.bin`
otherwise (`core/firmware.c:73-101`). All gp108 fwif tables use version 0.

| Path (gp108)             | linux-firmware target (symlink)  | Size    | Loader / user |
|--------------------------|----------------------------------|---------|---------------|
| acr/bl.bin               | gp102/acr/bl.bin                 | 0x500   | HS BL for "load" (SEC2) `subdev/acr/gp102.c:374` |
| acr/ucode_load.bin       | gp102/acr/ucode_load.bin         | 0x4300  | HS ACR load ucode (SEC2) |
| acr/unload_bl.bin        | gp102/acr/unload_bl.bin          | 0x500   | HS BL for "unload" (**PMU**) `gp102.c:379` |
| acr/ucode_unload.bin     | gp102/acr/ucode_unload.bin       | 0xd00   | HS unload ucode (**PMU**) |
| sec2/desc.bin            | gp102/sec2/**desc-1**.bin        | 0x290   | `nvfw_ls_desc_v1` (`engine/sec2/gp102.c:283`) |
| sec2/image.bin           | gp102/sec2/**image-1**.bin       | 0x1ac00 | SEC2 LS RTOS image |
| sec2/sig.bin             | gp102/sec2/**sig-1**.bin         | 0xc0    | `lsf_signature_v1` |
| gr/fecs_bl.bin           | gp107/gr/fecs_bl.bin             | 0x240   | FECS LS BL (`engine/gr/gm200.c:226`) |
| gr/fecs_inst.bin         | (real file)                      | 0x52a9  | FECS code |
| gr/fecs_data.bin         | (real file)                      | 0x8c8   | FECS data |
| gr/fecs_sig.bin          | (real file)                      | 0xc0    | `lsf_signature_v1` |
| gr/gpccs_bl.bin          | gp107/gr/gpccs_bl.bin            | 0x240   | GPCCS LS BL |
| gr/gpccs_inst.bin        | (real file)                      | 0x3327  | GPCCS code |
| gr/gpccs_data.bin        | (real file)                      | 0x82c   | GPCCS data |
| gr/gpccs_sig.bin         | (real file)                      | 0xc0    | `lsf_signature_v1` |
| gr/sw_nonctx.bin         | gp107/gr/sw_nonctx.bin           | 0x9c0   | AV list, 312 entries |
| gr/sw_ctx.bin            | gp107/gr/sw_ctx.bin              | 0x1770  | AIV list, 500 entries |
| gr/sw_bundle_init.bin    | gp102/gr/sw_bundle_init.bin      | 0x1e00  | AV list, 960 entries |
| gr/sw_method_init.bin    | gp102/gr/sw_method_init.bin      | 0x3000  | AV list, 1536 entries |
| nvdec/scrubber.bin       | gp102/nvdec/scrubber.bin         | 0xf00   | VPR scrubber (only if VPR locked) |

Note: gp108 SEC2 uses fwif `{0, gp102_sec2_load, &gp102_sec2, &gp102_sec2_acr_1}`
(`engine/sec2/gp108.c:33-35`) – version 0 file names, but the *v1 LS bootloader descriptor*
format (`gp102_sec2_acr_1`), matching the `-1` files the symlinks point at.

### 2.2 Common binary headers (`nv/include/nvfw/*.h`)

All fields u32 little-endian unless noted.

`nvfw_bin_hdr` (`fw.h:7`), at file offset 0:

| Off | Field |
|-----|-------|
| 0x00 | bin_magic (0x000010de = NVIDIA std, 0x3b1d14f0 = early nouveau-format) |
| 0x04 | bin_ver |
| 0x08 | bin_size |
| 0x0c | header_offset (→ type-specific header) |
| 0x10 | data_offset (→ payload) |
| 0x14 | data_size |

`nvfw_bl_desc` (`fw.h:18`), at `header_offset` of a BL file:

| Off | Field |
|-----|-------|
| 0x00 | start_tag (IMEM tag; IMEM VA = start_tag << 8) |
| 0x04 | dmem_load_off |
| 0x08 | code_off (relative to data_offset) |
| 0x0c | code_size |
| 0x10 | data_off |
| 0x14 | data_size |

`nvfw_hs_header` (`hs.h:7`), at `header_offset` of an HS ucode file:

| Off | Field |
|-----|-------|
| 0x00 | sig_dbg_offset  (file offset of debug signature(s)) |
| 0x04 | sig_dbg_size |
| 0x08 | sig_prod_offset (file offset of production signature(s)) |
| 0x0c | sig_prod_size   (one signature = 0x10 bytes here) |
| 0x10 | patch_loc  (magic 0x10de: *file offset of a u32* holding the image offset to patch) |
| 0x14 | patch_sig  (magic 0x10de: *file offset of a u32* holding the sig index offset) |
| 0x18 | hdr_offset (file offset of `nvfw_hs_load_header`) |
| 0x1c | hdr_size |

`nvfw_hs_load_header` (`hs.h:34`):

| Off | Field |
|-----|-------|
| 0x00 | non_sec_code_off |
| 0x04 | non_sec_code_size |
| 0x08 | data_dma_base (image offset of DMEM data) |
| 0x0c | data_size |
| 0x10 | num_apps |
| 0x14 | apps[num_apps] = secure code offsets, followed by apps[num_apps..2*num_apps) = sizes |

`nvfw_ls_desc_head` (`ls.h:7`) + v1 tail (`ls.h:40`), SEC2 `desc.bin`:

| Off | Field | gp108 value |
|-----|-------|-------------|
| 0x00 | descriptor_size | 0x290 |
| 0x04 | image_size | 0x6300 (not used) |
| 0x08 | tools_version | 2 |
| 0x0c | app_version | 0x015ccf3e |
| 0x10 | date[64] | "Mon Sep 18 15:46:9 2017" |
| 0x50 | bootloader_start_offset | 0 |
| 0x54 | bootloader_size | 0x192 |
| 0x58 | bootloader_imem_offset | 0xfd00 |
| 0x5c | bootloader_entry_point | 0xfd00 |
| 0x60 | app_start_offset | 0x200 |
| 0x64 | app_size | 0x1aa00 |
| 0x68 | app_imem_offset | 0 |
| 0x6c | app_imem_entry | 0x500 |
| 0x70 | app_dmem_offset | 0 |
| 0x74 | app_resident_code_offset | 0x500 |
| 0x78 | app_resident_code_size | 0x21b0 |
| 0x7c | app_resident_data_offset | 0x5300 |
| 0x80 | app_resident_data_size | 0x5474 |
| 0x84 | nb_imem_overlays / 0x88 nb_dmem_overlays / 0x8c load_ovl[64] / compressed | (unused) |

`lsf_signature_v1` (`acr.h:67`), the whole `*_sig.bin` file (must be exactly 0xc0 bytes,
`subdev/acr/gp102.c:178`):

| Off | Field |
|-----|-------|
| 0x00 | prd_keys[2][16] |
| 0x20 | dbg_keys[2][16] |
| 0x40 | b_prd_present |
| 0x44 | b_dbg_present |
| 0x48 | falcon_id (FECS=2, GPCCS=3, SEC2=7) |
| 0x4c | supports_versioning |
| 0x50 | version (→ `wpr_header_v1.bin_version`; FECS=2, GPCCS=2, SEC2=1) |
| 0x54 | depmap_count |
| 0x58 | depmap[88] |
| 0xb0 | kdf[16] |

### 2.3 Netlist ("sw_*") formats (`engine/gr/gk20a.c`)

| File | Entry | Parser | Applied by |
|------|-------|--------|------------|
| sw_nonctx.bin | `{u32 addr; u32 data}` (8 B) | `gk20a_gr_av_to_init` (`gk20a.c:37,74`), count=1 pitch=1 | `gf100_gr_mmio`: `wr32(addr,data)` (§6.2 step 3) |
| sw_ctx.bin | `{u32 addr; u32 index; u32 data}` (12 B) | `gk20a_gr_aiv_to_init` (`gk20a.c:80`), *index ignored* | `gf100_gr_mmio`: `wr32(addr,data)` (§6.5) |
| sw_bundle_init.bin | `{u32 addr; u32 data}` | `gk20a_gr_av_to_init` | `gf100_gr_icmd` (§6.4) |
| sw_method_init.bin | `{u32 addr; u32 data}`, addr = `(mthd>>2)<<16 \| class` | `gk20a_gr_av_to_method` (`gk20a.c:110`) | `gf100_gr_mthd` (§6.4) |

First entries (for sanity checks): sw_nonctx `{0x40880c,0}`, sw_ctx `{0x400204,0,0}`,
sw_bundle_init `{0x1000,2}`, sw_method_init `{0x0200c197,0}` (class 0xC197 PASCAL_B, mthd 0x800).
Files are loaded by `gk20a_gr_load_sw()` (`gk20a.c:294`) called from `gm200_gr_load()`
(`engine/gr/gm200.c:222-244`).

### 2.4 HS ACR ucode parsing (`nvkm_falcon_fw_ctor_hs`, `falcon/fw.c:215-305`)

Pseudo-code (values for the actual gp108 files in comments):
```
blob = read("acr/ucode_load.bin")
hdr  = bin_hdr(blob)                      // magic 0x10de, header_off 0x100, data_off 0x200, data_size 0x4100
hs   = hs_header(blob + hdr.header_offset)
img  = blob[hdr.data_offset .. +hdr.data_size]        // the "image"; copy into GPU-visible memory
if magic == 0x10de:
    loc = u32(blob + hs.patch_loc)        // 0x3820   (image offset to receive the signature)
    sig = u32(blob + hs.patch_sig)        // 0
else (0x3b1d14f0): loc = hs.patch_loc; sig = hs.patch_sig
sig_size = hs.sig_prod_size               // 0x10
sig_prod = blob[hs.sig_prod_offset + sig ..+0x10]    // 0x130
sig_dbg  = blob[hs.sig_dbg_offset  + sig ..+0x10]    // 0x120
lh = hs_load_header(blob + hs.hdr_offset) // 0x148
nmem_base = lh.non_sec_code_off  (0)      ; nmem_size = lh.non_sec_code_size (0x100)
imem_base_img = lh.apps[0] (0x100)        ; imem_base = ALIGN(apps[0],0x100) (0x100)
imem_size = lh.apps[num_apps] (0x2800)
dmem_base_img = lh.data_dma_base (0x2900) ; dmem_size = lh.data_size (0x1000)
bl = read("acr/bl.bin"); bh = bin_hdr(bl); bd = bl_desc(bl + bh.header_offset)
boot_addr = bd.start_tag << 8             // 0xfd00
boot_size = bd.code_size                  // 0x200
boot      = bl[bh.data_offset + bd.code_off ..+boot_size]
```
The image is put in a page-aligned, GPU-visible buffer (nouveau: `dma_alloc_noncoherent`,
target "HOST" = coherent sysmem, `core/firmware.c:162-169,239-252`). VRAM works as well.

Unload pair (PMU, not needed for first test): ucode_unload loc=0xa00, data_dma_base=0xa00,
data_size=0x100, apps=[0x100], sizes=[0x900]; unload_bl start_tag=0x100, code_size=0x200.

### 2.5 LS images

SEC2 (`nvkm_acr_lsfw_load_sig_image_desc_v1`, `subdev/acr/lsfw.c:161`, `lsfw_from_desc`
`lsfw.c:120-138`): image = `sec2/image.bin` verbatim (0x1ac00 B).
```
bootloader_size = ALIGN(desc.bootloader_size, 256)          = 0x200
bootloader_imem_offset = desc.bootloader_imem_offset         = 0xfd00
app_size = ALIGN(desc.app_size, 256)                         = 0x1aa00
app_start_offset, app_imem_entry, app_resident_*             = from desc
ucode_size = ALIGN(app_resident_data_offset,256)+bootloader_size = 0x5500
data_size  = app_size + bootloader_size - ucode_size         = 0x15700
```

FECS / GPCCS (`nvkm_acr_lsfw_load_bl_inst_data_sig`, `lsfw.c:249-322`): image is *built*:
```
bh = bin_hdr(bl) (magic 0x3b1d14f0, header_off 0x20, data_off 0x40); bd = bl_desc(bl+0x20)
bootloader_size        = ALIGN(bd.code_size,256)             FECS 0x100   GPCCS 0x100
bootloader_imem_offset = bd.start_tag << 8                   FECS 0x5c00  GPCCS 0x3400
app_start_offset       = bootloader_size                     0x100
app_imem_entry = 0; app_resident_code_offset = 0
app_resident_code_size = ALIGN(inst.size,256)                FECS 0x5300  GPCCS 0x3400
app_resident_data_offset = app_resident_code_size
app_resident_data_size = ALIGN(data.size,256)                FECS 0x900   GPCCS 0x900
app_size = code + data                                       FECS 0x5c00  GPCCS 0x3d00
img = zeroed[bootloader_size + app_size]                     FECS 0x5d00  GPCCS 0x3e00
img[0..bootloader_size]          = bl[bh.data_offset ..]     (copies 0x100 B from 0x40)
img[0x100 ..]                    = inst
img[0x100 + code_size ..]        = data
ucode_size = ALIGN(app_resident_data_offset,256)+bootloader_size   FECS 0x5400 GPCCS 0x3500
data_size  = app_size + bootloader_size - ucode_size               0x900 both
```

### 2.6 VPR scrubber (only if `0x100cd0` reports locked)

`gp102_fb_oneinit` (`subdev/fb/gp102.c:57-63`) builds an HS fw with **no BL**
(`nvkm_falcon_fw_ctor_hs(..., bl=NULL, "nvdec/scrubber", ..., nvdec falcon)`): magic 0x10de,
loc=0xc00, nmem 0..0x100, sec code 0x100..+0xb00, data at 0xc00 size 0x100. Boot via the NVDEC
falcon (`engine/nvdec/gm107.c`, debug reg F+0xd00, no inst block): `gm200_flcn_fw_load`
no-inst path (`falcon/gm200.c:284-287`: `mask F+0x624 bit7 =1; wr F+0x10c = 0`), PIO nmem →
IMEM 0 (tag 0), sec → IMEM 0x100 with secure bit, data → DMEM 0, then §3.6 boot with
`boot_addr = nmem_base = 0`, expect mbox0 == 0. Re-check 0x100cd0 afterwards.

---------------------------------------------------------------------------------------------

## 3. Falcon primitives (as used by nouveau on GP10x)

### 3.1 Bases
| Falcon | Base | Source |
|--------|------|--------|
| SEC2 | from TOP device info (expected **0x087000** on GP10x) | `engine/sec2/gp108.c:42` (addr 0 → `nvkm_top_addr`, `falcon/base.c:261`) |
| PMU | 0x10a000 | unload only |
| NVDEC | from TOP (expected 0x084000) | scrubber only |
| FECS | 0x409000 | `engine/gr/gf100.c:2641` |
| GPCCS (broadcast) | 0x41a000 | `engine/gr/gf100.c:2648` |

### 3.2 Register offsets used (falcon-relative)
| Off | Use in nouveau (name for orientation) |
|-----|------|
| 0x004 | IRQSCLR (write 1 to clear) |
| 0x008 | IRQSTAT (bit3 = ctx-switch/bind done, bit4 = HALT, bit6 = SWGEN0 "msgq") |
| 0x014 | IRQMCLR (0xffffffff masks all) |
| 0x01c | IRQDEST |
| 0x040 / 0x044 | MAILBOX0 / MAILBOX1 |
| 0x048 | ITFEN (bit0 CTXEN, bit1 MTHDEN) |
| 0x054 | SEC2 instance-block bind: `(1<<30) \| (target<<28) \| (inst_addr>>12)` |
| 0x058 | bit1 = trigger context load |
| 0x084 | written with BOOT0 (`rd32(0x000000)`) after enable |
| 0x090 | bit16 set during bind |
| 0x0a4 | bit3 set during bind |
| 0x0dc | bits 14:12 = bind/ctx status (5 = bound, 0 = idle) |
| 0x100 | CPUCTL: bit1 STARTCPU, bit4 HALTED, bit6 ALIAS_EN |
| 0x104 | BOOTVEC |
| 0x108 | HWCFG: IMEM size = (bits 8:0)<<8; DMEM size = (bits 17:9)<<8 (`base.c:273-275`) |
| 0x10c | DMACTL: bits 2:1 = IMEM/DMEM scrubbing busy |
| 0x12c | HWCFG1: version bits 3:0, secret bits 5:4, code ports 11:8, data ports 15:12 |
| 0x130 | CPUCTL_ALIAS (start when 0x100 bit6 set) |
| 0x148/0x14c | TRACEPC index / value (debug, `gm200.c:28-41`) |
| 0x180+0x10p / 0x184 / 0x188 | IMEMC / IMEMD / IMEMT (port p) |
| 0x1c0+8p / 0x1c4+8p | DMEMC / DMEMD |
| 0x3c0 | bit0 = falcon engine reset (pulse) |
| 0x408 | SEC2 "debug" register: bit20 = debug-fused (selects debug signatures) |
| 0x604 | FBIF_TRANSCFG[DMAIDX_VIRT=1]: bits 2:0 cleared for virtual/local-FB |
| 0x624 | FBIF_CTL: bit7 = allow physical DMA without ctx (no-inst path) |
| 0xa00+8i / 0xa04+8i | SEC2 CMDQ head / tail (`engine/sec2/gp102.c:214`) |
| 0xa30+8i / 0xa34+8i | SEC2 MSGQ head / tail (`gp102.c:215`) |
| 0xac0+8p / 0xac4+8p | SEC2 EMEMC / EMEMD (`falcon/gp102.c:25-64`) |

### 3.3 PIO (`falcon/gm200.c:43-120`, `falcon/base.c:120-209`)
- **IMEM write**: `wr F+0x180 = (sec?1<<28:0) | 1<<24 | imem_addr`; for every 256-byte chunk:
  `wr F+0x188 = tag++` then 64× `wr F+0x184 = word`. Length must be a multiple of 256.
- **DMEM write**: `wr F+0x1c0 = 1<<24 | dmem_addr`, then `wr F+0x1c4 = word` (auto-inc).
  Length multiple of 4. **DMEM read**: `wr F+0x1c0 = 1<<25 | addr`, `rd F+0x1c4`.
- **EMEM** (SEC2 only): any "DMEM" address ≥ `emem_addr = 0x01000000` is routed to EMEM with
  `addr -= 0x01000000` (`falcon/base.c:127-133`): write `F+0xac0 = 1<<24 | addr`, data to
  `F+0xac4`; read `F+0xac0 = 1<<25 | addr`, `rd F+0xac4`. The SEC2 RTOS queues live in EMEM.

### 3.4 Reset / enable for SEC2 (`nvkm_falcon_reset` = disable + enable, `falcon/base.c:243`)
`gm200_flcn_disable` (`gm200.c:184-215`) with `gp102_sec2_flcn` (`sec2/gp102.c:199-216`):
1. `mask F+0x048, 0x3, 0` ; `wr F+0x014 = 0xffffffff`
2. PMC: disable SEC2 (TOP reset bit, `nvkm_mc_disable`)
3. `gp102_flcn_reset_eng` (`falcon/gp102.c:67-82`): `mask F+0x3c0 bit0=1; udelay(10); bit0=0;`
   wait scrub: poll `F+0x10c & 0x6 == 0` (10 ms) (`gm200.c:141-152`; nouveau first does a
   no-op RMW of F+0x040).

`gm200_flcn_enable` (`gm200.c:155-181`):
1. `gp102_flcn_reset_eng` again (pulse 0x3c0 + scrub wait)
2. PMC: enable SEC2
3. scrub wait again
4. `wr F+0x084 = rd32(0x000000)`

On first acquire nouveau reads F+0x12c / F+0x108 to learn IMEM size (`code.limit`) — needed
for the BL placement in §4.7.

### 3.5 Instance-block bind for falcon DMA (`gm200_flcn_fw_load`, `gm200.c:249-283`)
Yes: the HS bootloader DMAs the ACR ucode **by virtual address** (ctx_dma = FALCON_DMAIDX_VIRT=1),
so SEC2 needs an instance block with a VMM. Exact sequence (target: 0 VRAM, 2 sysmem coherent,
3 sysmem non-coherent):
```
mask F+0x048, 0x1, 0x1                     // ITFEN.CTXEN
// gm200_flcn_bind_inst (gm200.c:132-138)
mask F+0x604, 0x7, 0x0                     // FBIF_TRANSCFG[1] = VIRT, local FB
wr   F+0x054, (1<<30) | (target<<28) | (inst_addr >> 12)
mask F+0x090, 0x10000, 0x10000
mask F+0x0a4, 0x8, 0x8
poll (10 ms): (F+0x008 & 0x8) && ((F+0x0dc >> 12) & 7) == 5     // bind_stat, bind_intr=true
mask F+0x004, 0x8, 0x8                     // clear ctxsw irq
mask F+0x058, 0x2, 0x2
poll (10 ms): ((F+0x0dc >> 12) & 7) == 0
```
(PMU uses a different variant with F+0xe00.. FBIF and F+0x480: `subdev/pmu/gm200.c:34-43`.)

### 3.6 HS boot (`gm200_flcn_fw_boot`, `gm200.c:218-246`)
```
wr F+0x040 = 0xcafebeef                    // sentinel (or caller value)
wr F+0x104 = boot_addr
wr F+0x100 = 0x2                           // STARTCPU
poll (2 s): F+0x100 & 0x10                 // HALTED
ok = (rd F+0x040 == mbox0_ok)              // "load": 0 ; "unload": 0x1d
if irqsclr: mask F+0x004 |= irqsclr        // 0x10 for ACR
```
On failure log F+0x040/0x044 and TRACEPC (§3.2).

### 3.7 LS falcon start (`nvkm_falcon_v1_start`, `falcon/v1.c:93-101`)
`if (rd F+0x100 & 0x40) wr F+0x130 = 2; else wr F+0x100 = 2;`

---------------------------------------------------------------------------------------------

## 4. ACR on GP108 (HS ucode on SEC2)

Function tables resolved for 0x138: `gp108_acr` (`subdev/acr/gp108.c:87-98`):
`load = {gm200_acr_hsfw_ctor, gp108_acr_load_0, NVKM_ACR_HSF_SEC2, boot_mbox0=0, intr_clear=0x10}`,
`unload = {..., gp108_acr_hsfw_0, NVKM_ACR_HSF_PMU, 0x1d, 0x10}`, `wpr_parse/layout/alloc/build/patch
= gp102_*`, `wpr_check = gm200_acr_wpr_check`, `init = gm200_acr_init`; **no `bootstrap_falcons`**
in the ACR func → booting FECS/GPCCS requires the SEC2 RTOS (`subdev/acr/base.c:144-154`).
`gp108_acr_load_0` = `{signature=gm200_flcn_fw_signature, reset=gm200_flcn_fw_reset,
setup=gp102_acr_load_setup, load=gm200_flcn_fw_load, load_bld=gp108_acr_hsfw_load_bld,
boot=gm200_flcn_fw_boot}` (`gp108.c:68-76`).

### 4.1 LS falcon list and order
`nvkm_acr_lsfw_add` appends in constructor order: GR ctor (layout order, `include/nvkm/core/layout.h:38`)
registers **FECS (id 2)** then **GPCCS (id 3)** (`engine/gr/gm200.c:226-237`), then SEC2 ctor
(`layout.h:51`) registers **SEC2 (id 7)**. PMU (gp102: no fw) and NVDEC (gm107: no fw) add
nothing. So `lsfw = [FECS, GPCCS, SEC2]`. `rtos` = SEC2 (the only LSF with
`bootstrap_falcon`); its `bootstrap_falcons = FECS|GPCCS|SEC2` (`sec2/gp102.c:276-279`) so nothing
is culled (`acr/base.c:263-281`). LSF per-falcon funcs: FECS `gp108_gr_fecs_acr` (flags 0),
GPCCS `gp108_gr_gpccs_acr` (flags `NVKM_ACR_LSF_FORCE_PRIV_LOAD` = 0x8), both `bld_size =
sizeof(flcn_bl_dmem_desc_v2)` (`engine/gr/gp108.c:59-72`); SEC2 `gp102_sec2_acr_1` (flags 0,
`flcn_bl_dmem_desc_v2`).

### 4.2 WPR layout (`gp102_acr_wpr_layout`, `subdev/acr/gp102.c:246-272`)
```
wpr = 11 * sizeof(wpr_header_v1)   // 11*0x18 = 0x108
wpr = ALIGN(wpr, 256) + 0x100      // shared sub-WPR headers area → 0x300
for lsfw in [FECS, GPCCS, SEC2]:
    wpr = ALIGN(wpr,256);  lsfw.offset.lsb = wpr; wpr += sizeof(lsb_header_v1)   // 0xf0
    wpr = ALIGN(wpr,4096); lsfw.offset.img = wpr; wpr += lsfw.img.size
    wpr = ALIGN(wpr,256);  lsfw.offset.bld = wpr
    lsfw.bl_data_size = ALIGN(lsfw.bld_size /*0x54*/, 256) = 0x100; wpr += 0x100
return wpr
```
GP108 result (offsets relative to WPR base):

| LSF | lsb | img | img.size | bld | end |
|-----|-----|-----|----------|-----|-----|
| FECS (2) | 0x0300 | 0x1000 | 0x5d00 | 0x6d00 | 0x6e00 |
| GPCCS (3) | 0x6e00 | 0x7000 | 0x3e00 | 0xae00 | 0xaf00 |
| SEC2 (7) | 0xaf00 | 0xb000 | 0x1ac00 | 0x25c00 | 0x25d00 |

`wpr_size = 0x25d00`.

### 4.3 Allocation (`gp102_acr_wpr_alloc`, `gp102.c:231-243`)
```
mem = VRAM alloc, size = ALIGN(wpr_size, 0x40000) << 1 (= 0x80000), align 0x40000
shadow_start = mem.addr                         // first half: we write the image here
wpr_start    = shadow_start + size/2            // second half: ACR copies + locks it
wpr_end      = wpr_start + size/2
```
All WPR structures below are written into the **shadow** half at the listed offsets.

### 4.4 WPR contents (`gp102_acr_wpr_build`, `gp102.c:188-228`)

`wpr_header_v1` (0x18 B, `nvfw/acr.h:22`), array at shadow+0, one per LSF in list order,
terminated by a u32 `0xffffffff` at `n*0x18`:

| Off | Field | FECS | GPCCS | SEC2 |
|-----|-------|------|-------|------|
| 0x00 | falcon_id | 2 | 3 | 7 |
| 0x04 | lsb_offset | 0x300 | 0x6e00 | 0xaf00 |
| 0x08 | bootstrap_owner | 7 (SEC2) | 7 | 7 |
| 0x0c | lazy_bootstrap | 1 | 1 | 0 (`rtos && id != rtos.id`) |
| 0x10 | bin_version | sig.version (2) | 2 | 1 |
| 0x14 | status | 1 (COPY) | 1 | 1 |
Terminator: `u32 @0x48 = 0xffffffff`.

`lsb_header_v1` (0xf0 B) = `lsf_signature_v1` (0xc0, copied verbatim from `*_sig.bin`) +
`lsb_header_tail` (`gm200_acr_wpr_build_lsb_tail`, `subdev/acr/gm200.c:94-111`):

| Off | Field | Formula | FECS | GPCCS | SEC2 |
|-----|-------|---------|------|-------|------|
| 0xc0 | ucode_off | offset.img | 0x1000 | 0x7000 | 0xb000 |
| 0xc4 | ucode_size | ucode_size | 0x5400 | 0x3500 | 0x5500 |
| 0xc8 | data_size | data_size | 0x900 | 0x900 | 0x15700 |
| 0xcc | bl_code_size | bootloader_size | 0x100 | 0x100 | 0x200 |
| 0xd0 | bl_imem_off | bootloader_imem_offset | 0x5c00 | 0x3400 | 0xfd00 |
| 0xd4 | bl_data_off | offset.bld | 0x6d00 | 0xae00 | 0x25c00 |
| 0xd8 | bl_data_size | bl_data_size | 0x100 | 0x100 | 0x100 |
| 0xdc | app_code_off | app_start_offset + app_resident_code_offset | 0x100 | 0x100 | 0x700 |
| 0xe0 | app_code_size | app_resident_code_size | 0x5300 | 0x3400 | 0x21b0 |
| 0xe4 | app_data_off | app_start_offset + app_resident_data_offset | 0x5400 | 0x3500 | 0x5500 |
| 0xe8 | app_data_size | app_resident_data_size | 0x900 | 0x900 | 0x5474 |
| 0xec | flags | lsf func flags | 0 | 0x8 | 0 |

Image: `shadow + offset.img ← lsfw.img` (§2.5).

BL data at `shadow + offset.bld`: `flcn_bl_dmem_desc_v2` (`nvfw/flcn.h:79`, packed, 0x54 B):

| Off | Field | FECS/GPCCS (`gp108_gr_acr_bld_write`, `engine/gr/gp108.c:40-57`) | SEC2 (`gp102_sec2_acr_bld_write_1`, `sec2/gp102.c:252-269`) |
|-----|-------|------|------|
| 0x00 | reserved[4] | 0 | 0 |
| 0x10 | signature[4] | 0 | 0 |
| 0x20 | ctx_dma | 0 (FALCON_DMAIDX_UCODE) | 6 (FALCON_SEC2_DMAIDX_UCODE) |
| 0x24 | code_dma_base (u64) | img+app_start+code_off: FECS 0x1100, GPCCS 0x7100 | img+app_start: 0xb200 |
| 0x2c | non_sec_code_off | 0 | 0x500 |
| 0x30 | non_sec_code_size | 0x5300 / 0x3400 | 0x21b0 |
| 0x34 | sec_code_off | 0 | 0 |
| 0x38 | sec_code_size | 0 | 0 |
| 0x3c | code_entry_point | 0 | 0x500 |
| 0x40 | data_dma_base (u64) | img+app_start+data_off: FECS 0x6400, GPCCS 0xa500 | 0xb200+0x5300 = 0x10500 |
| 0x48 | data_size | 0x900 | 0x5474 |
| 0x4c | argc | 0 | 1 |
| 0x50 | argv | 0 | 0x01000000 (SEC2 `emem_addr`) |

DMA enumerations (`include/nvkm/engine/falcon.h:9-14`): UCODE=0, VIRT=1, PHYS_VID=2,
PHYS_SYS_COH=3, PHYS_SYS_NCOH=4, SEC2_UCODE=6.

### 4.5 Patch (`gp102_acr_wpr_patch`, `gp102.c:144-171`)
`adjust = wpr_start - wpr_prev` (`wpr_prev` = 0 unless a reference WPR blob is used,
`acr/base.c:306`). For every wpr_header (until 0xffffffff) whose falcon is in the list, read its
lsb, then `bld_patch(lsb.tail.bl_data_off, adjust)`: for all three LSFs (v2 desc,
`engine/gr/gp108.c:28-37`, `sec2/gp102.c:241-249`): `code_dma_base += adjust; data_dma_base +=
adjust`. Result: BL descs carry **absolute VRAM physical addresses inside the (locked) WPR half**.
Flush the shadow writes to VRAM before booting ACR.

### 4.6 HS image preparation (once, `acr/base.c:323-353`, `falcon/fw.c:74-124`)
1. Allocate a 0x1000-byte VRAM instance block `acr_inst`; create a VMM (gp100), join it to
   `acr_inst` (PDB etc. per the MMU spec).
2. Map the HS image buffer (0x4100 B data, page-aligned to 0x5000) into that VMM with 4 KiB
   pages, non-priv: `fw_va`.
3. **Signature patch** (first boot only, `nvkm_falcon_fw_patch`, `fw.c:31-64`): select
   production signature unless `gm200_flcn_fw_signature` (`gm200.c:324-342`) says debug:
   `nvkm_falcon_enable(SEC2)` (§3.4) then `rd F+0x408 & 0x00100000` → debug sig. Copy the
   0x10-byte signature to `image[loc = 0x3820]`.
4. Reset SEC2 (`nvkm_falcon_reset`, §3.4).
5. **Descriptor patch** `gp102_acr_load_setup` (`subdev/acr/gp102.c:309-325`): at
   `image[dmem_base_img = 0x2900]` lies `flcn_acr_desc_v1` (`nvfw/acr.h:208`):

| Off (from 0x2900) | Field | Value written |
|-----|-------|------|
| 0x000 | reserved_dmem[0x200] | untouched |
| 0x200 | signatures[4] | untouched |
| 0x210 | wpr_region_id | 1 |
| 0x214 | wpr_offset | untouched (0) |
| 0x218 | mmu_memory_range | untouched |
| 0x21c | regions.no_regions | 2 |
| 0x220 | region_props[0].start_addr | wpr_start >> 8 |
| 0x224 | region_props[0].end_addr | wpr_end >> 8 |
| 0x228 | region_props[0].region_id | 1 |
| 0x22c | region_props[0].read_mask | 0xf |
| 0x230 | region_props[0].write_mask | 0xc |
| 0x234 | region_props[0].client_mask | 0x2 |
| 0x238 | region_props[0].shadow_mem_start_addr | shadow_start >> 8 |
| 0x23c..0x257 | region_props[1] | untouched |
| 0x258 | ucode_blob_size | untouched |
| 0x260 | ucode_blob_base (u64, 8-aligned) | untouched |
| 0x268 | vpr_desc{enabled,start,end,hdcp_policies} | untouched |

6. Flush the image to memory (nouveau: `dma_sync_single_for_device`).

### 4.7 Load (`gm200_flcn_fw_load` BL path, `falcon/gm200.c:249-297`)
1. §3.5 bind: `acr_inst` (target 0 = VRAM).
2. PIO the 0x200-byte BL into IMEM at `imem_addr = code.limit - 0x200` (with 64 KiB IMEM:
   0xfe00), starting tag `boot_addr >> 8 = 0xfd`, non-secure.
3. `gp108_acr_hsfw_load_bld` (`subdev/acr/gp108.c:28-48`): PIO 0x54 bytes into DMEM @0:

| Field | Value |
|-------|-------|
| ctx_dma | 1 (VIRT) |
| code_dma_base | fw_va |
| non_sec_code_off / size | 0 / 0x100 |
| sec_code_off / size | 0x100 / 0x2800 |
| code_entry_point | 0 |
| data_dma_base | fw_va + 0x2900 |
| data_size | 0x1000 |
| argc / argv | 0 / 0 |

(reserved/signature words 0.) The BL then DMAs non-secure code to IMEM 0, secure code to
IMEM 0x100 (secure), data (incl. the patched `flcn_acr_desc_v1`) to DMEM 0.

### 4.8 Boot, success criteria, WPR verification
1. §3.6 with `boot_addr = 0xfd00`, `mbox0_ok = 0`, `irqsclr = 0x10`. Success: halted within
   2 s and `MAILBOX0 == 0`.
2. `gm200_acr_wpr_check` (`subdev/acr/gm200.c:53-62`):
```
wr32(0x100cd4, 2); start = (u64)(rd32(0x100cd4) & 0xffffff00) << 8
wr32(0x100cd4, 3); limit = ((u64)(rd32(0x100cd4) & 0xffffff00) << 8) + 0x20000
require start == wpr_start && limit == wpr_end      (acr/base.c:105-112)
```
3. Mark ACR done. Next: SEC2 engine init (§5.1). At this point the HS ucode has copied the
   shadow into the WPR, validated all LS signatures, and pre-loaded SEC2 itself with its LS BL
   (non-lazy LSF owned by SEC2) leaving it halted; nouveau does **not** load anything into SEC2
   before starting it.

### 4.9 Unload (teardown only; skip for first test)
`nvkm_acr_unload` (`acr/base.c:75-86`) boots "unload" on the **PMU** falcon (unload_bl +
ucode_unload, `gp108_acr_hsfw_0`, expect mbox0 = 0x1d). Needs PMU falcon bind via
`gm200_pmu_flcn_bind_inst` (`subdev/pmu/gm200.c:34-43`). Not specified further here.

---------------------------------------------------------------------------------------------

## 5. SEC2 LS RTOS and the bootstrap protocol

### 5.1 Start (`nvkm_sec2_init`, `engine/sec2/base.c:75-93`)
```
wr F+0x014 = 0xffffffff          // mask all host-visible falcon irqs (RTOS re-enables its own)
initmsg_done = false
start falcon (§3.7)              // runs the LS BL pre-loaded by ACR → RTOS
```
nouveau then gets the init message from the SEC2 interrupt (`gp102_sec2_intr`,
`sec2/gp102.c:152-196`: IRQSTAT & IRQDEST mask, bit6 = message, bit4 = halt). For a polling
implementation: poll (≤1 s) until `rd F+0xa30 != rd F+0xa34` (msgq head ≠ tail); also treat
`F+0x100 & 0x10` (halted) as fatal (dump mailboxes / TRACEPC).

### 5.2 Init message (`gp102_sec2_initmsg`, `sec2/gp102.c:121-150`; `nvkm_falcon_msgq_recv_initmsg`, `falcon/msgq.c:154-174`)
```
msgq.head_reg = F+0xa30 ; msgq.tail_reg = F+0xa34
pos = rd(F+0xa34)                         // offset of the message (EMEM-range address)
read 0x20 bytes at "DMEM" pos (→ EMEM, §3.3)
require hdr.size == 0x20, hdr.unit_id == 0x01 (NV_SEC2_UNIT_INIT), msg_type == 0x00
wr F+0xa34 = pos + 0x20                   // commit (ALIGN(size,4))
```
`nv_sec2_init_msg` (`nvfw/sec2.h:16`, 0x20 B):

| Off | Field |
|-----|-------|
| 0x00 | hdr {u8 unit_id, u8 size, u8 ctrl_flags, u8 seq_id} |
| 0x04 | u8 msg_type |
| 0x05 | u8 num_queues |
| 0x06 | u16 os_debug_entry_point |
| 0x08 | queue_info[0] {u32 offset; u16 size; u8 index; u8 id} |
| 0x10 | queue_info[1] |
| 0x18 | u32 sw_managed_area_offset |
| 0x1c | u16 sw_managed_area_size |

For each queue_info: `id == 1` (MSGQ) → msgq head = `0xa30 + index*8`, tail = `0xa34 +
index*8`, base offset; otherwise (CMDQ) → head = `0xa00 + index*8`, tail = `0xa04 + index*8`,
base `offset`, `size` (`falcon/cmdq.c:175-188`, `msgq.c:177-188`).

### 5.3 Command queue protocol (`falcon/cmdq.c`, `falcon/msgq.c`, `falcon/qmgr.c`)
Header for both directions (`include/nvkm/core/falcon.h:180-188`): `{u8 unit_id; u8 size; u8
ctrl_flags; u8 seq_id}`.

Send (`nvkm_falcon_cmdq_send`, `cmdq.c:123-166`):
```
seq = free id in 0..15
cmd.seq_id = seq; cmd.ctrl_flags = 0x3            // STATUS | INTR
size = ALIGN(cmd.size, 4)
head = rd(cmdq.head_reg); tail = rd(cmdq.tail_reg)
if head >= tail:                                  // has_room, cmdq.c:25-48
    free = cmdq.offset + cmdq.size - head - 4
    if size > free: rewind = true; head = cmdq.offset
if head < tail: free = tail - head - 1
require size <= free (else retry up to 2 s)
pos = rd(cmdq.head_reg)
if rewind: write {unit_id=0x00 (REWIND), size=4} at pos; pos = cmdq.offset
write cmd bytes at pos (EMEM); pos += size
wr cmdq.head_reg = pos
```
Receive (`msgq.c:51-151`): while `head != tail`: `pos = rd(tail)`; if `head < pos` then
`pos = msgq.offset` (wrap); read 4-byte hdr at pos (pos += 4), require `hdr.size <= 128`, read
`hdr.size-4` more bytes (pos += ALIGN); `wr tail = pos`; dispatch by `hdr.seq_id`.

**ACR_CMD_BOOTSTRAP_FALCON** (`gp102_sec2_acr_bootstrap_falcon`, `sec2/gp102.c:58-75`;
struct `nvfw/sec2.h:71`), 16 bytes:

| Off | Field | Value |
|-----|-------|-------|
| 0x00 | unit_id | 0x08 (NV_SEC2_UNIT_ACR) |
| 0x01 | size | 0x10 |
| 0x02 | ctrl_flags | 0x03 |
| 0x03 | seq_id | seq |
| 0x04 | cmd_type (u8) | 0x00 (BOOTSTRAP_FALCON) |
| 0x05..0x07 | pad | 0 |
| 0x08 | flags | 0 (RESET_YES) |
| 0x0c | falcon_id | 2 (FECS) or 3 (GPCCS) |

Reply `nv_sec2_acr_bootstrap_falcon_msg` (`nvfw/sec2.h:79`), 16 bytes: hdr (seq_id echoes),
`u8 msg_type @4`, `u32 error_code @8`, `u32 falcon_id @0xc`. **Success iff error_code == 0**
(`sec2/gp102.c:39-56`). nouveau waits ≤1 s per command, sends FECS first then GPCCS
(`for_each_set_bit` over mask 0b1100, `acr/base.c:162-166`).

Polling recipe for completion: after writing the command, poll msgq head ≠ tail (≤1 s), read
reply, check `seq_id`, `error_code`, `falcon_id`. Clear `F+0x004` bit 6 if set.

After a successful bootstrap the target falcon has its LS BL in IMEM (at `bl_imem_off`) and BL
descriptor in DMEM and is **not running**; GR starts it (§6.3).

---------------------------------------------------------------------------------------------

## 6. GR (PGRAPH) bring-up

Resolved function table for 0x138: `gp108_gr_fwif = {0, gm200_gr_load, &gp107_gr,
&gp108_gr_fecs_acr, &gp108_gr_gpccs_acr}` (`engine/gr/gp108.c:87-92`). `gp107_gr`
(`engine/gr/gp107.c:29-65`):

| Hook | Implementation |
|------|----------------|
| oneinit_tiles | gm200_gr_oneinit_tiles (`gm200.c:159`) → gf100_gr_oneinit_tiles for 1×3 |
| oneinit_sm_id | gm200_gr_oneinit_sm_id → gf100_gr_oneinit_sm_id (`gf100.c:1896`) |
| init | gf100_gr_init (`gf100.c:2343`) |
| init_gpc_mmu | gm200_gr_init_gpc_mmu (`gm200.c:114`) |
| init_vsc_stream_master | gk104 (`gk104.c:430`) |
| init_zcull | gf117_gr_init_zcull (`gf117.c:124`) |
| init_num_active_ltcs | gm200 (`gm200.c:106`) |
| init_rop_active_fbps | gp100 (`gp100.c:94`) |
| init_swdx_pes_mask | gp102 (`gp102.c:86`) |
| init_fecs_exceptions | gp100 (`gp100.c:88`) |
| init_ds_hww_esr_2 | gm200 (`gm200.c:98`) |
| init_sked_hww_esr | gk104 (`gk104.c:391`) |
| init_419cc0 | gf100 (`gf100.c:2238`) |
| init_ppc_exceptions | gk104 (`gk104.c:415`) |
| init_tex_hww_esr | gf100 (`gf100.c:2224`) |
| init_504430 | gm107 (`gm107.c:302`) |
| init_shader_exceptions | gp100 (`gp100.c:72`) |
| init_rop_exceptions | gf100 (`gf100.c:2202`) |
| init_exception2 | gf100 (`gf100.c:2193`) |
| absent | init_bios, init_400054, init_419c9c, init_40601c, init_419eb4, init_r405a14, init_fs, clkgate_pack, init_40a790, init_4188a4 |
| rops | gm200_gr_rops = `rd32(0x12006c)` (unmasked!) |
| fecs.reset | gf100_gr_fecs_reset (`gf100.c:2467`) |
| grctx | gp107_grctx (`ctxgp107.c:32-58`) |
| zbc | gp102_gr_zbc |
| sclass | 0x902D, 0xA140, 0xC197, **0xC1C0** |

### 6.1 oneinit (`gf100_gr_oneinit`, `gf100.c:1989-2062`)
1. (Interrupt handler registration; `nvkm_pmu_pgob` is a no-op on gp102 PMU.)
2. `rop_nr = rd32(0x12006c)` (use `& 0xf` defensively; nouveau's gp100 variant masks it in
   `init_rop_active_fbps`).
3. `gpc_nr = rd32(0x409604) & 0x1f`. For each gpc: `tpc_nr[g] = rd32(GPC_UNIT(g,0x2608))`;
   `tpc_max = max`, `tpc_total += `. For `p < func.ppc_nr (=1)`:
   `ppc_tpc_mask[g][p] = rd32(GPC_UNIT(g, 0x0c30 + p*4))`; if non-zero: `ppc_nr[g]++`,
   `ppc_mask[g] |= 1<<p`, `ppc_tpc_nr[g][p] = popcount8(mask)`, track `ppc_tpc_min/max`;
   `ppc_total += ppc_nr[g]`. (0x022430/0x022434 are only used by `gf100_grctx_generate_r4060a8`,
   not on this path.)
4. Global buffers (VRAM; nouveau `NVKM_MEM_TARGET_INST_SR_LOST`):
   | Buffer | Size (gp107_grctx) | Align |
   |--------|------|-------|
   | pagepool | 0x20000 | 0x100 |
   | bundle_cb | 0x3000 | 0x100 |
   | attrib_cb | `gp102_grctx_generate_attrib_cb_size` (`ctxgp102.c:86-96`) = `ALIGN((alpha_nr_max*tpc_total + gpc_nr*gfxp_nr*func.ppc_nr*ppc_tpc_max)*0x20, 128)`; GP108 = **0x9f780** | 0x1000 |
   (no `unknown_size` buffer on gp107.)
5. `tile[] = 0xff…`; `oneinit_tiles` (`gf100.c:1913-1987`). GP108 (tpc_total=3):
   `screen_tile_row_offset = 2`, `tile = [0,0,0,0xff…]`.
6. SM ids (`gf100.c:1896-1911`): `for tpc in 0..tpc_max: for gpc: if tpc < tpc_nr[gpc]:
   sm[sm_nr++] = (gpc,tpc)`. GP108: sm0=(0,0) sm1=(0,1) sm2=(0,2).

### 6.2 init (`gf100_gr_init_` `gf100.c:2064-2113` → `gf100_gr_init` `gf100.c:2342-2464`)
0. **NvGrResetWar** (default on for 0x137/0x138, `gf100.c:2070-2095`): `mask 0x000200, 0x1000,
   0; rd 0x200; sleep 50 ms; mask 0x000200, 0x1000, 0x1000; rd 0x200`. Must happen after SEC2
   is running and before any GR register access (works around PRI hangs after SEC2 boots GR
   falcons).
1. `mask 0x400500, 0x00010001, 0`
2. `gm200_gr_init_gpc_mmu`: `0x418880 = rd(0x100c80) & 0xf0001fff; 0x418890 = 0; 0x418894 = 0;
   0x4188b4 = rd(0x100cc8); 0x4188b8 = rd(0x100ccc); 0x4188b0 = rd(0x100cc4)`
3. `sw_nonctx`: for each entry `wr32(addr, data)` (`gf100_gr_mmio`, `gf100.c:1078-1093`)
4. `gf100_gr_wait_idle` (§6.4)
5. `0x503018 = 1` (vsc stream master)
6. zcull (`gf117.c:124-150`):
```
tile_nr = func.gpc_nr*func.tpc_nr (=6); bank[]=0
for i in 0..tile_nr step 8: data=0
   for j in 0..8 while i+j < tpc_total: data |= bank[tile[i+j]] << (j*4); bank[tile[i+j]]++
   wr GPC_BCAST(0x980 + (i/8)*4) = data
for g: GPC_UNIT(g,0x914) = row_off<<8 | tpc_nr[g]; GPC_UNIT(g,0x910) = 0x40000 | tpc_total
       GPC_UNIT(g,0x918) = ceil(0x800000 / tpc_total)
wr GPC_BCAST(0x3fd4) = ceil(0x800000 / tpc_total)
```
   GP108: `0x418980=0x210, 0x500914=0x203, 0x500910=0x40003, 0x500918=0x2aaaab, 0x41bfd4=0x2aaaab`.
7. `0x4188ac = rd(0x100800); 0x41833c = rd(0x100804)` (num active LTCs)
8. `fbp = rd(0x12006c) & 0xf; mask 0x408850, 0xf, fbp; mask 0x408958, 0xf, fbp`
9. `mask = Σ_g (rd(GPC_UNIT(g,0xc50)) & 0xf) << (g*4); wr 0x4181d0 = mask`
10. `0x400500 = 0x00010001`
11. `0x400100 = 0xffffffff; 0x40013c = 0xffffffff; 0x400124 = 0x00000002`
12. `0x409c24 = 0x000e0002` (FECS exceptions, gp100)
13. `0x405848 = 0xc0000000; mask 0x40584c, 1, 1`
14. `0x404000 = 0xc0000000; 0x404600 = 0xc0000000; 0x408030 = 0xc0000000`
15. `0x406018 = 0xc0000000; 0x404490 = 0xc0000000`
16. `0x407020 = 0x40000000` (SKED HWW ESR)
17. `0x405840 = 0xc0000000; 0x405844 = 0x00ffffff`
18. `mask 0x419cc0, 8, 8`; each TPC: `TPC_UNIT(g,t,0x48c) = 0xc0000000`
19. each present PPC: `PPC_UNIT(g,p,0x038) = 0xc0000000`
20. each GPC: `GPC_UNIT(g,0x420|0x900|0x1028|0x824) = 0xc0000000`; each TPC:
    `TPC_UNIT(0x508) = 0xffffffff; TPC_UNIT(0x50c) = 0xffffffff; TPC_UNIT(0x224) = 0xc0000000;
    TPC_UNIT(0x084) = 0xc0000000; TPC_UNIT(0x430) = 0xc0000000; TPC_UNIT(0x644) = 0x00dffffe;
    TPC_UNIT(0x64c) = 0x00000105`; then `GPC_UNIT(g,0x2c90) = 0xffffffff; GPC_UNIT(g,0x2c94) =
    0xffffffff`
21. each ROP r < rop_nr: `ROP_UNIT(r,0x144) = 0x40000000; ROP_UNIT(r,0x070) = 0x40000000;
    ROP_UNIT(r,0x204) = 0xffffffff; ROP_UNIT(r,0x208) = 0xffffffff`
22. `0x400108 = 0x400138 = 0x400118 = 0x400130 = 0xffffffff; 0x40011c = 0x400134 = 0xffffffff`
23. ZBC table init `gf100_gr_zbc_init` (`gf100.c:1005-1042`) – optional for compute (§9).
24. `gf100_gr_init_ctxctl` → `gf100_gr_init_ctxctl_ext` (§6.3) because `gr->firmware = true`.
25. Enable GR interrupt delivery in MC (if using IRQs).

### 6.3 FECS/GPCCS start and FECS method interface (`gf100_gr_init_ctxctl_ext`, `gf100.c:1750-1829`)
1. `nvkm_mc_unk260(0)` – no-op on gp100 MC (no `unk260` hook).
2. Both falcons are ACR-managed → `nvkm_acr_bootstrap_falcons(mask = 1<<2 | 1<<3)` → §5.3
   BOOTSTRAP_FALCON(2) then (3).
3. `wr 0x409800 = 0; wr 0x41a10c = 0; wr 0x40910c = 0`
4. Start GPCCS then FECS (§3.7 with F=0x41a000, then F=0x409000).
5. Poll (2 s) `rd 0x409800 & 1` → FECS ready; else -EBUSY (dump `gf100_gr_ctxctl_debug`:
   F+0x400, F+0x800..0x81c for 0x409000 and `0x502000 + g*0x8000`).
6. Watchdog: `wr 0x409800 = 0; wr 0x409500 = 0x7fffffff; wr 0x409504 = 0x21` (no wait).
7. Context image size: `wr 0x409800 = 0; wr 0x409500 = 0; wr 0x409504 = 0x10`; poll (2 s)
   until `rd 0x409800 != 0` → `gr_size`.
8. (nouveau also queries ZCULL size, mthd 0x16, and PM size, mthd 0x25; same pattern; not needed
   for compute.)

FECS method interface summary (`gf100.c:750-980`):

| Method (0x409504) | Data (0x409500) | Pre-clear | Completion | Purpose |
|------|------|------|------|------|
| 0x03 | 0x80000000 \| inst>>12 | mask 0x409800 0x30→0 | 0x409800 bit4 ok / bit5 err | bind pointer (golden ctx) |
| 0x04 | 0xffffffff (via ctrl_ctxsw) | 0x409804=~0, 0x409800=0 | 0x409804 == 1 ok / 2 err | halt pipeline |
| 0x09 | 0x80000000 \| inst>>12 | mask 0x409800 0x3→0 | 0x409800 bit0 ok / bit1 err | WFI + golden save |
| 0x10 | 0 | 0x409800=0 | 0x409800 != 0 → value | ctx image size |
| 0x16 | 0 | 0x409800=0 | value | zcull image size |
| 0x21 | timeout | 0x409800=0 | (none) | watchdog |
| 0x25 | 0 | 0x409800=0 | value | PM image size |
| 0x30/0x31/0x32 | 1 (+0x409810) | | | ELPG reglist (disabled, `if (0)`) |
| 0x38 / 0x39 | 0xffffffff | 0x409804=~0, 0x409800=0 | 0x409804 == 1 / 2 | stop / start ctxsw |

### 6.4 Register-list helpers
- `gf100_gr_wait_idle` (`gf100.c:1049-1076`): loop ≤2 s: `rd 0x400700` (refresh);
  `enabled = rd 0x200 & 0x1000`; `ctxsw = rd(0x2640 + gr_engn_id*8) & 0x8000` (busy&chsw,
  `engine/fifo/gk104.c:204-216`); `busy = rd 0x40060c & 1`; done when `!enabled || (!busy &&
  !ctxsw)`.
- `gf100_gr_icmd` (bundles, `gf100.c:1095-1133`): `wr 0x400208 = 0x80000000`; for each entry:
  if first or data changed: `wr 0x400204 = data` (and `0x40020c = data>>32` for 64-bit packs, not
  used); `wr 0x400200 = addr`; if `(addr & 0xffff) == 0xe100` (GO_IDLE) → wait_idle; poll (2 s)
  `!(rd 0x400700 & 4)`. Finally `wr 0x400208 = 0`.
- `gf100_gr_mthd` (`gf100.c:1135-1158`): for each entry: if first or data changed `wr 0x40448c =
  data`; `wr 0x404488 = 0x80000000 | (mthd_idx << 16) | class` — equivalently
  `0x80000000 | file_entry.addr`.

### 6.5 Golden context generation (once; `gf100_gr_chan_new` `gf100.c:376-482` → `gf100_grctx_generate` `ctxgf100.c:1435-1560`)
Needs: a channel instance block `inst` whose VMM is the channel VMM `vmm`; pagepool/bundle/
attrib mapped into `vmm` (PRIV mappings, `gf100.c:383-426`, attrib is PRIV on GP100+).
During generation `chan->mmio == NULL`, so every "patch_wr32" is a direct `wr32`
(`ctxgf100.c:994-1004`).
```
 1. wr 0x404170 = 0x12; poll(2s) !(rd 0x404170 & 0x10)            // FE power force-on
 2. gf100_gr_fecs_reset: wr 0x409614 = 0x70; udelay 10; mask 0x409614, 0x700, 0x700;
    udelay 10; rd 0x409614                                           (gf100.c:2467-2476)
 3. wr 0x404170 = 0x10; poll(2s) !(rd 0x404170 & 0x10)            // FE power auto
 4. wr 0x40802c = 1                                                // init SCC RAM
 5. data = VRAM alloc(0x80000 /*CB_RESERVED*/ + gr_size); va = map(vmm, data) (non-priv)
 6. inst[0x210] = lo32(va + 0x80000) | 4 ; inst[0x214] = hi32(va + 0x80000)
 7. FECS mthd 0x03 (bind pointer) data 0x80000000 | (inst_addr >> 12)   (inst must be VRAM)
 8. data[0x1c]=1, data[0x20]=0, data[0x28]=0, data[0x2c]=0   // NOTE: nouveau writes these at the
    start of `data` (inside CB_RESERVED), not at the ctx image; reproduce as-is.
 9. grctx.main (gf100_grctx_generate_main, ctxgf100.c:1341-1431):
    a. sw_ctx: for each entry wr32(addr, data)
    b. wait_idle
    c. idle_timeout = rd 0x404154; wr 0x404154 = 0
    d. pagepool (gp100, ctxgp100.c:33-39): 0x40800c = pp>>8; 0x408010 = 0x8007d800;
       0x419004 = pp>>8; 0x419008 = 0
    e. bundle (gm107, ctxgm107.c:879-890): 0x408004 = bcb>>8; 0x408008 = 0x80000000|(0x3000>>8);
       0x418e24 = bcb>>8; 0x418e28 = 0x80000030; 0x4064c8 = (min(0x180, 0x3000/0x20)<<16)|0x300
       = 0x01800300
    f. attrib_cb (gp100 → gm107 → gf100; ctxgp100.c:84-90, ctxgm107.c:936-941, ctxgf100.c:1052-1057):
       0x418810 = 0x80000000|acb>>12; 0x419848 = 0x10000000|acb>>12; 0x419c2c = 0x10000000|acb>>12;
       0x419b00 = acb>>12; 0x419b04 = 0x80000000 | (attrib_size >> 7)
    g. attrib (gp102, ctxgp102.c:39-83) with gp107 constants attrib_nr=0x540, alpha_nr=0x800,
       alpha_nr_max=0xc00, gfxp_nr=0xe94:
       0x405830 = attrib_nr; 0x40585c = alpha_nr; 0x4064c4 = ((alpha_nr/4)<<16)|0xffff
       ao = 0; bo = alpha_nr_max*tpc_total; n = 0
       for g, for p < func.ppc_nr (n++ even if absent): if ppc present:
          as = alpha_nr*ppc_tpc_nr[g][p]; bs = attrib_nr*ppc_tpc_max; gs = gfxp_nr*ppc_tpc_max
          PPC_UNIT(g,p,0xc0) = gs; GPC_UNIT(g,0xc44+p*4) = bs; PPC_UNIT(g,p,0xf4) = bo;
          PPC_UNIT(g,p,0xf0) = bs; bo += gs; PPC_UNIT(g,p,0xe4) = as; PPC_UNIT(g,p,0xf8) = ao;
          ao += alpha_nr_max*ppc_tpc_nr[g][p]; wr (0x418ea0 + n*4) = bs
       0x4181e4 = 0x100; 0x41befc = 0x100
       GP108: 0x405830=0x540 0x40585c=0x800 0x4064c4=0x0200ffff 0x5030c0=0x2bbc 0x500c44=0xfc0
              0x5030f4=0x2400 0x5030f0=0xfc0 0x5030e4=0x1800 0x5030f8=0 0x418ea0=0xfc0
    h. unkn (gk104, ctxgk104.c:894-903): set bits: 0x418c6c|=1, 0x41980c|=0x10, 0x41be08|=4,
       0x4064c0|=0x80000000, 0x405800|=0x08000000, 0x419c00|=8
    i. floorsweep (ctxgf100.c:1302-1339):
       - per SM s=(g,t) (gm107 sm_id, ctxgm107.c:950-956): TPC_UNIT(g,t,0x698)=s;
         GPC_UNIT(g,0xc10+t*4)=s; TPC_UNIT(g,t,0x088)=s
       - num_tpc_per_gpc (gf100.c:2169-2184) for i in 0..4: data = Σ_{j<8} tpc_nr[8i+j]<<(4j);
         wr 0x405870+4i (DS) then wr 0x406028+4i (PD). GP108: 0x3,0,0,0 to both.
       - rop_mapping (gf117, ctxgf117.c:198-233):
         data[i/6] |= (tile[i]&7) << ((i%6)*5) for i<32; shift/ntpcv: ntpcv=tpc_total, shift
         until bit4 set; d0 = ntpcv<<16 | shift<<21 | ((32 % ntpcv)<<24);
         d1 = Σ_{i=1..6} ((1<<(i+5)) % ntpcv) << ((i-1)*5)
         0x418bb8 = tpc_total<<8 | row_off; 0x418b08+4i = data[i] (i<6);
         0x41bfd0 = tpc_total<<8 | row_off | d0; 0x41bfe4 = d1; 0x41bf00+4i = data[i];
         0x4078bc = tpc_total<<8 | row_off; 0x40780c+4i = data[i]
         GP108: data = {0x0e738000, 0x0e739ce7 ×4, 0xe7}; 0x418bb8 = 0x4078bc = 0x302;
         0x41bfd0 = 0x08780302; 0x41bfe4 = 0x11044110
       - dist_skip_table (gm200, ctxgm200.c:83-102): 8 words at 0x4064d0 (GP108: all 0)
       - 0x406500 = 0
       - 0x405b00 = tpc_total<<8 | gpc_nr (GP108 0x301)
       - 0x4041c4 = Σ_g ((1<<tpc_nr[g])-1) << (g*func.tpc_nr) (GP108 0x7)
       - smid_config (gp100, ctxgp100.c:105-124): dist[s/4] |= (g<<4|t) << ((s%4)*8);
         gpcs[g + func.gpc_nr*(t/4)] |= s << ((t%4)*8); wr 0x405b60+4i = dist[i] for
         i < ceil(tpc_total/4); wr 0x405ba0+4i = gpcs[i] for i<16. GP108: 0x405b60=0x20100,
         0x405ba0=0x20100, rest 0.
    j. wait_idle
    k. icmd(sw_bundle_init)  (sw_veid / bundle64 packs absent → icmd still toggles 0x400208)
    l. wr 0x404154 = idle_timeout
    m. mthd(sw_method_init)
    n. r419a3c (gm200): mask 0x419a3c, 0x14, 0
    o. wait_idle
10. FECS mthd 0x09 (WFI golden save) data 0x80000000 | (inst_addr>>12); then mask 0x409b00,
    0x80000000, 0
11. golden[0..gr_size) = data[0x80000 ..]       // keep in system RAM
12. inst[0x210] = 0; inst[0x214] = 0; unmap/free `data`
```
nouveau generates this on the first channel's real instance block. Implementation option: use
a dedicated scratch instance block joined to any VMM that maps pagepool/bundle/attrib at the
same VAs that real channels will use (the VAs are baked into the golden image via the direct
writes; per-channel mmio lists rewrite them anyway, §6.6).

### 6.6 Per-channel GR context (`gf100_gr_chan_new` + `gf100_gr_chan_bind`, `gf100.c:319-482`; FIFO `gk104_ectx_ctor/bind`, `engine/fifo/gk104.c:134-188`)
For each channel that will use GR:
1. Map pagepool, bundle_cb, attrib_cb into the channel VMM (PRIV). (One mapping per VMM.)
2. Allocate `mmio` list: 0x1000 B VRAM, align 0x100; map PRIV → `mmio_va`.
3. Fill `mmio` with `{u32 addr, u32 data}` pairs (`ctxgf100.c:1002-1003`) – the same writes as
   §6.5 9d–9g using this channel's VAs: pagepool (4), bundle (5), attrib_cb (5), attrib (12 on
   GP108: 3 + 7 per present PPC + 2) ⇒ `mmio_nr = 52` words (26 pairs).
4. Context image: allocate `gr_size` bytes VRAM (4 KiB aligned, it is mapped with 4 KiB pages),
   copy golden, then patch (firmware path, `gf100.c:339-349`):
   | Offset | Value |
   |--------|-------|
   | 0x10 | mmio_nr / 2 (pair count) |
   | 0x14 | lo32(mmio_va) |
   | 0x18 | hi32(mmio_va) |
   | 0x1c | 1 |
   | 0x20 | 0 |
   | 0x28 | 0 |
   | 0x2c | 0 |
   | 0xf4 | 0 |
   | 0xf8 | 0 |
5. Map the context image into the channel VMM **PRIV**, 4 KiB pages (`gk104_ectx_ctor`) →
   `ctx_va`.
6. Channel instance block: `inst[0x210] = lo32(ctx_va) | 4`, `inst[0x214] = hi32(ctx_va)`
   (`gk104_ectx_bind`, GR → ptr0 = 0x210). Do this before the channel is scheduled; a GR
   channel without a valid context pointer raises PBDMA "CTXNOTVALID" (`0x040148` bit 31).

FECS applies the mmio list on first load of the context.

### 6.7 Error detection (polling equivalents of `gf100_gr_intr`, `gf100.c:1606-1697`)
| Register | Meaning | Clear |
|----------|---------|-------|
| 0x400100 | GR intr: bit0 notify, bit4 ILLEGAL_MTHD, bit5 ILLEGAL_CLASS, bit20 DATA_ERROR (code 0x400110), bit21 TRAP, bit19 FECS (→0x409c18) | write same bits; then `0x400500 = 0x00010001` |
| 0x400704 / 0x400708 | trapped method addr (`mthd=addr&0x3ffc`, `subc=(addr>>16)&7`) / data | |
| 0x409b00 | current ctx inst (bits 27:0 = inst>>12) | |
| 0x400108 | TRAP: bit0 DISPATCH (0x404000), bit1 M2MF (0x404600), bit3 CCACHE (0x408030), bit4 SHADER (0x405840), bit6 UNK6 (0x40601c), bit7 MACRO (0x404490), bit8 SKED (0x407020), bit24 GPC (0x400118 per-GPC mask), bit25 ROP | each sub-status: write 0xc0000000 (SKED: 0x40000000), then bit in 0x400108 |
| GPC_UNIT(g,0x2c90) | GPC trap: bit0 PROP/ROP, bit1 ZCULL(0x900), bit2 CCACHE(0x1028), bit3 ESETUP(0x824), bit16+t TPC t | write mask |
| TPC_UNIT(g,t,0x508) | TPC: bit0 TEX(0x224), bit1 MP, bit2 POLY(0x084), bit3 L1C(0x48c), bit4 MPC(0x430) | |
| TPC_UNIT(g,t,0x648) | MP warp error code (low 16 bits; 0x09 ILLEGAL_INSTR_ENCODING, 0x0e OOR_ADDR, 0x0f MISALIGNED_ADDR, 0x10 INVALID_ADDR_SPACE …, `gf100.c:1256-1279`) | write 0 |
| TPC_UNIT(g,t,0x650) | MP global error (bit31 TIMEOUT, bit2 MULTIPLE_WARP_ERRORS …) | write value back |
| 0x407020 | SKED errors (bit13 REGISTER_COUNT, bit20 PROGRAM_OFFSET, bit23 CTA_THREAD_DIMENSION_ZERO …, `gf100.c:1206-1222`) | 0x40000000 |
| 0x409c18 | FECS host interrupt status | write to 0x409c20 |
| 0x400700, 0x40060c | GR status / busy | |
Also check PBDMA (0x040108 + id*0x2000) and MMU fault buffers (other spec).

---------------------------------------------------------------------------------------------

## 7. Compute launch with PASCAL_COMPUTE_B (0xC1C0)

Nouveau DRM itself pushes **no** compute/3D state for user channels; all of it comes from
userspace. Reference implementations: NVK (`mesa/src/nouveau/vulkan/nvk_cmd_dispatch.c:32-89`,
`nvk_queue.c:60-160`, dispatch `nvk_cmd_dispatch.c:300-357`), NAK QMD builder
(`mesa/src/nouveau/compiler/nak/qmd.rs:505-549, 842-881`), gallium
(`src/gallium/drivers/nouveau/nvc0/nve4_compute.c:44-160, 636-680, 784-880`).

### 7.1 Push buffer encoding (Fermi+ host, `mesa/src/nouveau/headers/nv_push.h:106-165`)
- Incrementing: `hdr = 0x20000000 | count<<16 | subc<<13 | (mthd>>2)`, followed by `count` data.
- Immediate (data ≤ 0x1fff): `hdr = 0x80000000 | data<<16 | subc<<13 | (mthd>>2)`.
- NVK uses subchannel **1** for compute (`nv_push.h:81-87`). Any of 0..4 works if consistent.

### 7.2 One-time compute state (per channel)

| Method | Off | Data | Required? |
|--------|-----|------|-----------|
| SET_OBJECT | 0x0000 | `class_id=0xC1C0 \| engine_id(20:16)=0` | yes |
| SET_PROGRAM_REGION_A | 0x1608 | code_base_va >> 32 (16:0) | yes (pre-Volta: QMD has 32-bit PROGRAM_OFFSET relative to this) |
| SET_PROGRAM_REGION_B | 0x160c | lo32(code_base_va) | yes |
| SET_SHADER_LOCAL_MEMORY_WINDOW | 0x077c | 0xff000000 | yes (NVK) |
| SET_SHADER_SHARED_MEMORY_WINDOW | 0x0214 | 0xfe000000 | yes (NVK) |
| SET_SHADER_LOCAL_MEMORY_A/B | 0x0790/0x0794 | slm_va hi (16:0) / lo | recommended (needed if any lmem/CRS spill) |
| SET_SHADER_LOCAL_MEMORY_NON_THROTTLED_A/B/C | 0x02e4/0x02e8/0x02ec | bytes_per_tpc hi / lo / 0xff | with SLM |
| SET_SHADER_LOCAL_MEMORY_THROTTLED_A/B/C | 0x02f0/0x02f4/0x02f8 | same | with SLM (pre-Volta only) |
| SET_TEX_HEADER_POOL_A/B/C | 0x1574/0x1578/0x157c | | no (no textures) |
| SET_TEX_SAMPLER_POOL_A/B/C | 0x155c/0x1560/0x1564 | | no |
| SET_SPA_VERSION | 0x0310 | gallium writes 0x400; NVK writes nothing | no |
| SET_SELECT_MAXWELL_TEXTURE_HEADERS | 0x0218 | only MAXWELL_COMPUTE_A in NVK | no |

SLM sizing (NVK rule): `bytes_per_tpc` multiple of 0x8000 (`nvk_queue.c:131`); for a first test
allocate `0x8000 * tpc_total` (0x18000 on GP108) and use `bytes_per_tpc = 0x8000`.

Shader heap: shaders are placed at offsets from `code_base_va` with **0x80-byte alignment**
(`nvk_shader.c:629-637`) and the heap is **over-allocated by 2 KiB** after the last shader for
I-cache prefetch (`nvk_device.c:331-339`).

### 7.3 Per-dispatch commands (`nvk_cmd_dispatch.c:340-352`, `nvk_cmd_buffer.c:620-660`, `nvk_query_pool.c:425-447`)

| Step | Method | Off | Data |
|------|--------|-----|------|
| optional | INVALIDATE_SHADER_CACHES_NO_WFI | 0x1698 | instruction(bit0)\|global_data(bit4)\|constant(bit12) = 0x1011 |
| optional | INVALIDATE_SKED_CACHES | 0x0298 | 0 (NVK, ≥ Maxwell B) |
| launch | SEND_PCAS_A | 0x02b4 | qmd_va >> 8 (QMD 256-B aligned) |
| launch | SEND_SIGNALING_PCAS_B | 0x02bc | invalidate(bit0)\|schedule(bit1) = 0x3 |
| wait | WAIT_FOR_IDLE | 0x0110 | 0 |
| flush | INVALIDATE_SHADER_CACHES | 0x021c | data(bit4)\|flush_data(bit2) = 0x14 (implies WFI) |
| signal | SET_REPORT_SEMAPHORE_A | 0x1b00 | sem_va >> 32 (7:0) |
| | SET_REPORT_SEMAPHORE_B | 0x1b04 | lo32(sem_va) |
| | SET_REPORT_SEMAPHORE_C | 0x1b08 | payload |
| | SET_REPORT_SEMAPHORE_D | 0x1b0c | operation(1:0)=0 RELEASE, structure_size(28)=1 ONE_WORD → 0x10000000 (flush_disable bit2 = 0) |

Compute's report semaphore has no pipeline-location field, hence the explicit WAIT_FOR_IDLE
(NVK comment `nvk_query_pool.c:428-438`). Alternative: host semaphore after the GR work (C06F
`SEMAPHOREA..D` 0x10..0x1c, D = OPERATION_RELEASE 2 | RELEASE_SIZE 4-byte bit24, release WFI
enabled by default) – also valid. The QMD can also release a semaphore itself
(SEMAPHORE_RELEASE_ENABLE0 + RELEASE0_*), not needed.

### 7.4 QMD v02_01 (256 bytes, 64 dwords; `clc0c0qmd.h:462-659`)
NAK uses `clc0c0::QMDV02_01` for **every** class ≥ PASCAL_COMPUTE_A, including 0xC1C0
(`qmd.rs:505-549, 895, 942`); gallium does the same (`nve4_compute.c:636-680`).
(`clc1c0qmd.h` only contains V01_07/V02_00 – do not use it.) Unlisted bits = 0.

| Field | Bits (MW) | Dword:bits | Value for the test |
|-------|-----------|-----------|--------------------|
| QMD_GROUP_ID | 133:128 | 4:5..0 | 0 |
| SM_GLOBAL_CACHING_ENABLE | 134 | 4:6 | 1 (NAK, gallium) |
| IS_QUEUE | 136 | 4:8 | 0 |
| SEMAPHORE_RELEASE_ENABLE0/1 | 138/139 | 4:10/11 | 0 |
| INVALIDATE_TEXTURE_HEADER/SAMPLER/DATA_CACHE | 186/187/188 | 5:26/27/28 | 0 |
| INVALIDATE_SHADER_DATA_CACHE | 189 | 5:29 | 1 |
| INVALIDATE_INSTRUCTION_CACHE | 190 | 5:30 | 1 |
| INVALIDATE_SHADER_CONSTANT_CACHE | 191 | 5:31 | 1 |
| PROGRAM_OFFSET | 287:256 | 8 | shader_va − code_base_va (0x80-aligned) |
| RELEASE_MEMBAR_TYPE | 366 | 11:14 | 1 FE_SYSMEMBAR (gallium) |
| CWD_MEMBAR_TYPE | 369:368 | 11:17..16 | 1 L1_SYSMEMBAR (gallium) |
| SEQUENTIALLY_RUN_CTAS | 370 | 11:18 | 0 |
| API_VISIBLE_CALL_LIMIT | 378 | 11:26 | 1 NO_CHECK (NAK/gallium) |
| SAMPLER_INDEX | 382 | 11:30 | 0 INDEPENDENTLY |
| CTA_RASTER_WIDTH | 415:384 | 12 | grid.x (≥1) |
| CTA_RASTER_HEIGHT | 431:416 | 13:15..0 | grid.y (≥1) |
| CTA_RASTER_DEPTH | 463:448 | 14:15..0 | grid.z (≥1) |
| DEPENDENT_QMD_POINTER | 511:480 | 15 | 0 |
| SHARED_MEMORY_SIZE | 561:544 | 17:17..0 | ALIGN(smem,0x100) = 0 |
| QMD_VERSION | 579:576 | 18:3..0 | 1 |
| QMD_MAJOR_VERSION | 583:580 | 18:7..4 | 2 |
| CTA_THREAD_DIMENSION0 | 607:592 | 18:31..16 | block.x |
| CTA_THREAD_DIMENSION1 | 623:608 | 19:15..0 | block.y (≥1) |
| CTA_THREAD_DIMENSION2 | 639:624 | 19:31..16 | block.z (≥1) |
| CONSTANT_BUFFER_VALID(i) | 640+i | 20:i | bit0 = 1 (cb0) |
| RELEASE0_ADDRESS_LOWER/UPPER, REDUCTION_*, STRUCTURE_SIZE, PAYLOAD | 736..831 | 23..25 | 0 |
| SHADER_LOCAL_MEMORY_LOW_SIZE | 951:928 | 29:23..0 | ALIGN(slm_per_thread,0x10) = 0 |
| BARRIER_COUNT | 959:955 | 29:31..27 | 0 |
| SHADER_LOCAL_MEMORY_HIGH_SIZE | 983:960 | 30:23..0 | 0 |
| REGISTER_COUNT | 991:984 | 30:31..24 | ≥ highest GPR+1 (use 8) |
| SHADER_LOCAL_MEMORY_CRS_SIZE | 1015:992 | 31:23..0 | 0 (NAK: ALIGN(crs,0x200); gallium 0x800) |
| SASS_VERSION | 1023:1016 | 31:31..24 | 0 (not set by NAK/gallium for v2.1) |
| CONSTANT_BUFFER_ADDR_LOWER(i) | 1055+64i:1024+64i | 32+2i | lo32(cb_va) (256-B aligned) |
| CONSTANT_BUFFER_ADDR_UPPER(i) | 1072+64i:1056+64i | 33+2i:16..0 | hi(cb_va) |
| CONSTANT_BUFFER_INVALIDATE(i) | 1074+64i | 33+2i:18 | 0 |
| CONSTANT_BUFFER_SIZE_SHIFTED4(i) | 1087+64i:1075+64i | 33+2i:31..19 | size>>4 (size ≤ 64 KiB, 16-B multiple) |

Worked example (code_base_va = 0x1_0000_0000, shader at offset 0, cb0 at 0x1_0010_0000 size
0x100, grid 1×1×1, block 32×1×1, 8 regs). Non-zero dwords:
```
dw4  = 0x00000040   dw5  = 0xe0000000   dw8  = 0x00000000   dw11 = 0x04014000
dw12 = 0x00000001   dw13 = 0x00000001   dw14 = 0x00000001   dw18 = 0x00200021
dw19 = 0x00010001   dw20 = 0x00000001   dw30 = 0x08000000   dw32 = 0x00100000
dw33 = 0x00800001
```

Builder pseudo-code (port of `qmd.rs` `qmd_impl_*` macros):
```rust
fn set(q: &mut [u32; 64], hi: u32, lo: u32, v: u64) { // MW(hi:lo), may straddle dwords
    for b in lo..=hi { let bit = (v >> (b - lo)) & 1;
        let (w, s) = ((b / 32) as usize, b % 32);
        q[w] = (q[w] & !(1 << s)) | ((bit as u32) << s); } }
```

### 7.5 cbuf0 contents for the test shader
| Offset | Value |
|--------|-------|
| 0x0 | lo32(out_va) |
| 0x4 | hi32(out_va) |
| 0x8 | base value (e.g. 0xcafe0000) |
Rest zero; cb VA 256-B aligned (`nvk_min_cbuf_alignment` = 256 pre-Turing,
`nvk_physical_device.h:63-66`). There is no hardware-reserved compute cbuf layout on Pascal.

### 7.6 Complete GPFIFO segment (subchannel 1)
```
0x20012000 0x0000c1c0                       SET_OBJECT
0x20022582 hi(code_base) lo(code_base)      SET_PROGRAM_REGION_A/B
0x200121df 0xff000000                       SET_SHADER_LOCAL_MEMORY_WINDOW
0x20012085 0xfe000000                       SET_SHADER_SHARED_MEMORY_WINDOW
0x200221e4 hi(slm) lo(slm)                  SET_SHADER_LOCAL_MEMORY_A/B       (optional)
0x200320b9 0x0 0x8000 0xff                  ..._NON_THROTTLED_A/B/C           (optional)
0x200320bc 0x0 0x8000 0xff                  ..._THROTTLED_A/B/C               (optional)
0x901125a6                                  INVALIDATE_SHADER_CACHES_NO_WFI = 0x1011
0x200120ad (qmd_va >> 8)                    SEND_PCAS_A
0x800320af                                  SEND_SIGNALING_PCAS_B = 3
0x80002044                                  WAIT_FOR_IDLE = 0
0x80142087                                  INVALIDATE_SHADER_CACHES = 0x14
0x200426c0 hi(sem) lo(sem) payload 0x10000000   SET_REPORT_SEMAPHORE_A..D
```
CPU side: poll `*(u32*)sem == payload` (timeout ~1 s); on timeout run §6.7 dump. Then check
`out[i] == 0xcafe0000 + i` for i in 0..32.

---------------------------------------------------------------------------------------------

## 8. SM61 shader binary

### 8.1 Approach and why
- NAK route: NAK (`mesa/src/nouveau/compiler/nak`) is a Rust crate that depends on NIR via
  bindgen and the full Mesa meson build; the lab host has cargo/gcc but no meson/ninja, so no
  standalone NAK compile path exists without building Mesa. Not used.
- Used: **envytools envyas/envydis** (`github.com/envytools/envytools`, built in
  `/tmp/envy/envytools/build/envydis/` on the lab host with a pip-installed cmake), ISA
  `-m gm107` (Maxwell/Pascal SASS share the encoding; Pascal SM61 adds no change for these
  opcodes).
- Encoding (`envydis/gm107.c:55-104`, NAK `sm50.rs:238-246, 3383-3468`): code is groups of
  4×64-bit words: one control word + 3 instructions. Control word = 3×21-bit fields at bit
  `21*k` (+ top bit unused); each field: `stall[3:0] | yield[4] | wr_bar[7:5] (7=none) |
  rd_bar[10:8] (7=none) | wait_mask[16:11] | reuse[20:17]`. Variable-latency producers (S2R,
  STG reads) set a scoreboard barrier; consumers wait on it. Every instruction here also
  stalls 15 cycles (conservative).
- Memory order: each 64-bit word stored little-endian, **low dword first** (envyas prints
  low, high).

### 8.2 Variant A (buf[tid] = c0[0x8] + tid), 0x60 bytes
Source (`envyas -m gm107 -w`):
```
sched (st 0xf wr 0x0) (st 0xf wt 0x1) (st 0xf)
mov $r0 $tidx                 // S2R R0, SR_TID.X        (writes scoreboard 0)
mov $r2 c0[0x0] 0xf           // MOV R2, c[0x0][0x0]    (waits scoreboard 0)
mov $r3 c0[0x4] 0xf           // MOV R3, c[0x0][0x4]
sched (st 0xf) (st 0xf) (st 0xf)
iscadd cc $r2 $r0 $r2 0x2     // ISCADD.CC R2, R0, R2, 2   (R2 = addr_lo + tid*4)
iadd x $r3 $r3 $r255          // IADD.X R3, R3, RZ
iadd $r4 $r0 c0[0x8]          // IADD R4, R0, c[0x0][0x8]
sched (st 0xf rd 0x0) (st 0xf wt 0x1) (st 0xf)
stg e b32 ncg[$r2] $r4        // STG.E [R2], R4            (read scoreboard 0)
exit                          // EXIT                      (waits scoreboard 0)
bra 0x58                      // BRA self (padding)
```
Words (u32, memory order):
```
0xfde0070f 0x001fbc01  0x02170000 0xf0c80000  0x00070002 0x4c980780  0x00170003 0x4c980780
0xfde007ef 0x001fbc00  0x00270002 0x5c188100  0x0ff70303 0x5c100800  0x00270004 0x4c100000
0xfde000ef 0x001fbc01  0x00070204 0xeedc2000  0x0007000f 0xe3000000  0xff87000f 0xe2400fff
```
QMD: REGISTER_COUNT ≥ 5 (use 8), block (32,1,1). Result: `out[i] = c0[8] + i`.

### 8.3 Variant B (single store of a constant), 0x40 bytes – first bring-up
```
sched (st 0xf) (st 0xf) (st 0xf)
mov $r2 c0[0x0] 0xf ; mov $r3 c0[0x4] 0xf ; mov32i $r4 0x12345678 0xf
sched (st 0xf rd 0x0) (st 0xf wt 0x1) (st 0xf)
stg e b32 ncg[$r2] $r4 ; exit ; bra 0x38
```
```
0xfde007ef 0x001fbc00  0x00070002 0x4c980780  0x00170003 0x4c980780  0x6787f004 0x01012345
0xfde000ef 0x001fbc01  0x00070204 0xeedc2000  0x0007000f 0xe3000000  0xff87000f 0xe2400fff
```
Writes 0x12345678 to `*(u32*)c0[0..8]` (every thread writes the same address; harmless).

### 8.4 Field cross-check (hand decode)
- S2R `0xf0c8000002170000`: opcode 0xf0c8, Rd bits 7:0 = 0, pred bits 19:16 = 7 (PT), SR bits
  27:20 = 0x21 (SR_TID.X).
- MOV c `0x4c98078000070002`: Rd=2, cbuf offset (bits 33:20) = 0 (word units), bank (38:34)=0,
  bits 42:39 = 0xf.
- ISCADD.CC `0x5c18810000270002`: Ra (15:8)=R0, Rb (27:20)=R2, shift (43:39)=2, CC bit 47.
- IADD.X `0x5c1008000ff70303`: Rd=R3, Ra=R3, Rb=0xff (RZ), X bit 43.
- STG.E `0xeedc200000070204`: base 0xeed8, size (50:48)=4 (32-bit), E bit 45, Ra=R2, Rd=R4,
  imm offset 0.
- EXIT `0xe30000000007000f`, BRA-self `0xe2400fffff87000f` (rel. offset −8) are the canonical
  encodings seen in cuobjdump output.

### 8.5 Validation
1. Round-trip: `envyas -m gm107 -w t.s -o t.hex; envydis -m gm107 -w -n < t.hex` (done; output
   matches the source above).
2. If a CUDA toolkit is available anywhere: `nvdisasm -b SM61 -hex` on the raw binary.
3. Hardware: run §7.6 with Variant B, then Variant A; on failure read TPC_UNIT(0,t,0x648/0x650)
   (warp/global ESR) and 0x407020 (SKED) per §6.7.
Unverified on hardware: the yield bit is left 0 in all slots (nouveau codegen default `0x7e0`
style); if the SM reports nothing and nothing is written, try Variant B with all
`sched` fields `(st 0xf yl)`.

---------------------------------------------------------------------------------------------

## 9. What can be skipped for the first compute test

| Item | Skip? | Notes |
|------|-------|-------|
| ACR unload (PMU) | skip | only for teardown; reset GPU instead |
| ZBC table init (§6.2 step 23) | skip | 3D clears only; touches LTC ZBC tables |
| ZCULL ctx size query, PM size query, ELPG | skip | |
| Interrupt handlers (GR, SEC2) | skip | use polling (§5.1, §5.3, §6.7) |
| ZCULL init (§6.2 step 6) | keep (cheap; affects golden ctx) | |
| Exception enables (§6.2 steps 11-22) | keep | required to *see* errors; harmless |
| 3D state, SET_OBJECT for 0xC197/0x902D/0xA140 | skip | |
| Preemption/GfxP/CILP buffers | skip | nouveau never sets them on Pascal |
| Texture header/sampler pools | skip | |
| SLM / CRS (SET_SHADER_LOCAL_MEMORY_*) | can skip for Variants A/B (CRS_SIZE 0, no lmem) | set it if any SKED/MP error mentions local memory |
| SET_SPA_VERSION | skip | NVK does not write it |
| VPR scrub | conditional | required if 0x100cd0 bit4 set |
| NvGrResetWar | **keep** | GP108-specific PRI hang workaround |
| WPR build + ACR HS + SEC2 RTOS + BOOTSTRAP_FALCON | **required** | FECS/GPCCS are secure-boot-only on GP108 (no ACR func `bootstrap_falcons`) |
| sw_nonctx / sw_ctx / sw_bundle_init / sw_method_init | **required** | |
| Golden context + per-channel ctx + mmio list + inst 0x210 | **required** | |
| pagepool / bundle / attrib buffers | **required** | referenced by the context; attrib is sized for 3D but must exist |
| Floorsweep registers (SM ids, tpc masks, smid_config) | **required** | otherwise CTAs are not distributed |

---------------------------------------------------------------------------------------------

## 10. Uncertainties and things to verify on hardware

1. **SEC2 falcon base and PMC reset bit** come from TOP in nouveau (not hard-coded). Expected
   base 0x087000; verify by reading F+0x12c (HWCFG1) / F+0x108 and that they look sane.
2. **SEC2 IMEM size** (`code.limit`) determines BL placement (`limit - 0x200`); read F+0x108
   rather than assuming 64 KiB.
3. Falcon register *names* in §3.2 are best-effort labels; offsets/values are exact from nouveau.
4. `gm200_gr_rops` returns the raw `0x12006c`; if it has high bits set, `init_rop_exceptions`
   would loop over garbage – mask with 0xf.
5. The GP108 example values (§6.1-6.5) assume 1 GPC / 3 TPC / PPC mask 0x7; always compute from
   probed registers.
6. nouveau writes `data[0x1c..0x2c]` at the start of the golden scratch buffer (inside the
   0x80000 reserved area), not at the context image (§6.5 step 8). Reproduced verbatim; probably
   a nouveau quirk.
7. Golden-context VAs: nouveau generates the golden image with the first channel's VAs; the
   direct register writes during generation are captured in the image, and per-channel mmio
   lists re-patch them. Using identical VAs in all channels avoids any doubt.
8. Shader control words (yield bit, stall counts) are validated only by envydis round-trip, not
   on silicon.
9. QMD: CRS size 0 with no SLM configured is what NAK does for simple shaders; gallium always
   uses 0x800 with SLM configured. If launch errors mention local memory, configure SLM and set
   CRS to 0x800.
10. Whether VPR is locked at boot on this Lenovo board is unknown; check 0x100cd0.
11. Re-running ACR "load" on an already-locked WPR is expected to fail (HS ucode returns a
    non-zero mailbox); reset the GPU between attempts or implement the PMU unload path.
12. Interrupt-free polling of SEC2 messages relies on the msgq head/tail registers only; nouveau
    uses the SWGEN0 interrupt (IRQSTAT bit 6) as the trigger.
