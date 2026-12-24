//! BAR0 register offsets used so far. Each is a plain read without side
//! effects; nothing in this module is written yet.

/// PMC: chip identification. `nvkm/engine/device/base.c` (nvkm_device_ctor).
pub const PMC_BOOT_0: u32 = 0x000000;
/// PMC: endianness switch; reads 0 on a little-endian configured GPU.
pub const PMC_BOOT_1: u32 = 0x000004;
/// PMC: pending interrupt summary.
pub const PMC_INTR_0: u32 = 0x000100;
/// PMC: engine enable bits.
pub const PMC_ENABLE: u32 = 0x000200;

/// PTIMER: 64-bit nanosecond time, low/high words. `nvkm/subdev/timer/nv04.c`.
pub const PTIMER_TIME_0: u32 = 0x009400;
pub const PTIMER_TIME_1: u32 = 0x009410;

/// Fuses: bit0/bit2 = copy engine 0/2 disabled. `nvkm/subdev/devinit/gm107.c`.
pub const FUSE_CE_DISABLE: u32 = 0x021c00;
/// Fuses: bit0 = display engine disabled (expected on a 3D-controller dGPU).
pub const FUSE_DISP_DISABLE: u32 = 0x021c04;

/// Bit 1 set once VBIOS devinit has run; clears on suspend.
/// `nvkm/subdev/devinit/gf100.c` (gf100_devinit_preinit).
pub const DEVINIT_STATUS: u32 = 0x02240c;
pub const DEVINIT_STATUS_DONE: u32 = 1 << 1;

/// Number of frame-buffer partitions. `nvkm/subdev/fb/ramgf108.c`.
pub const TOP_NUM_FBPS: u32 = 0x022438;

/// BAR0 mirror of PCI configuration space. `nvkm/subdev/pci/`.
pub const PCFG_MIRROR: u32 = 0x088000;

/// Hardware straps.
pub const PEXTDEV_BOOT_0: u32 = 0x101000;

/// Local memory size (GP102+). `nvkm/subdev/fb/gp102.c` (gp102_fb_vidmem_size).
pub const FB_MMU_LOCAL_MEMORY_RANGE: u32 = 0x100ce0;

/// Registers PascalProbe reads, in order, with the names it publishes.
pub const PROBE_REGS: &[(u32, &str)] = &[
    (PMC_BOOT_0, "NV_PMC_BOOT_0"),
    (PMC_BOOT_1, "NV_PMC_BOOT_1"),
    (PMC_INTR_0, "NV_PMC_INTR_0"),
    (PMC_ENABLE, "NV_PMC_ENABLE"),
    (PCFG_MIRROR, "NV_PCFG_ID"),
    (PCFG_MIRROR + 4, "NV_PCFG_CMDSTAT"),
    (PEXTDEV_BOOT_0, "NV_PEXTDEV_BOOT_0"),
    (DEVINIT_STATUS, "NV_DEVINIT_STATUS"),
    (FUSE_CE_DISABLE, "NV_FUSE_CE_DISABLE"),
    (FUSE_DISP_DISABLE, "NV_FUSE_DISP_DISABLE"),
    (TOP_NUM_FBPS, "NV_TOP_NUM_FBPS"),
    (FB_MMU_LOCAL_MEMORY_RANGE, "NV_FB_LOCAL_MEMORY_RANGE"),
];

/// Decode `FB_MMU_LOCAL_MEMORY_RANGE` into bytes, as gp102_fb_vidmem_size does.
pub fn vidmem_size(range: u32) -> u64 {
    let lmag = u64::from((range & 0x0000_03f0) >> 4);
    let lsca = range & 0x0000_000f;
    let size = lmag << (lsca + 20);
    if range & 0x4000_0000 != 0 { size / 16 * 15 } else { size }
}

/// Values the GPU's priv ring returns for an access that faulted
/// (0xbadf....) or for a powered-off / unclaimed register range.
pub fn is_priv_error(v: u32) -> bool {
    (v & 0xffff_0000) == 0xbadf_0000 || v == 0xffff_ffff
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vidmem_2gib() {
        // lmag=2, lsca=10 -> 2 << 30
        assert_eq!(vidmem_size((2 << 4) | 10), 2 << 30);
    }

    #[test]
    fn vidmem_ecc_fraction() {
        assert_eq!(vidmem_size(0x4000_0000 | (4 << 4) | 10), (4u64 << 30) / 16 * 15);
    }

    #[test]
    fn priv_errors() {
        assert!(is_priv_error(0xbadf_1100));
        assert!(is_priv_error(0xffff_ffff));
        assert!(!is_priv_error(0x1380_00a1));
    }
}
