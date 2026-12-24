//! PCIe link speed of the GPU's own port. The VBIOS leaves GP10x links at
//! 2.5 GT/s (the GPU picks the rate through its XP block, 0x8c040), whatever both
//! ends support. This raises it to the fastest rate the GPU reports, following
//! nouveau's gk104 PCIe code (nouveau has no PCIe hooks for Pascal; the
//! registers are unchanged).

use crate::platform::Platform;

/// PCIe configuration space mirror in BAR0.
const CFG: u32 = 0x88000;

/// Link speed codes as in LnkSta/LnkCtl2: 1 = 2.5, 2 = 5.0, 3 = 8.0 GT/s.
pub struct LinkChange {
    pub before: u32,
    pub after: u32,
    pub width: u32,
    pub target: u32,
}

fn pcie_cap<P: Platform + ?Sized>(p: &P) -> Option<u32> {
    let mut off = p.rd32(CFG + 0x34) & 0xfc;
    for _ in 0..48 {
        if off < 0x40 {
            return None;
        }
        let hdr = p.rd32(CFG + off);
        if hdr & 0xff == 0x10 {
            return Some(off);
        }
        off = (hdr >> 8) & 0xfc;
    }
    None
}

fn link_status<P: Platform + ?Sized>(p: &P, cap: u32) -> (u32, u32) {
    let sta = p.rd32(CFG + cap + 0x10) >> 16;
    (sta & 0xf, (sta >> 4) & 0x3f)
}

fn mask<P: Platform + ?Sized>(p: &P, r: u32, m: u32, v: u32) {
    let o = p.rd32(r);
    p.wr32(r, (o & !m) | v);
}

/// Raises the link to the GPU's maximum supported rate; `None` if the GPU or
/// its config mirror does not report PCIe gen2+ support.
pub fn link_to_max<P: Platform + ?Sized>(p: &P) -> Option<LinkChange> {
    let cap = pcie_cap(p)?;
    let xp = p.rd32(0x8c1c0);
    if xp & 0x4 == 0 {
        return None;
    }
    let target = match xp & 0x30_0000 {
        0x00_0000 => 3,
        0x10_0000 => 2,
        _ => 1,
    };
    let (before, width) = link_status(p, cap);
    if before >= target {
        return Some(LinkChange { before, after: before, width, target });
    }
    // capability the GPU advertises (gf100/gk104_pcie_set_cap_speed)
    if target >= 2 {
        mask(p, 0x02241c, 0x80, 0x80);
    }
    let cap_code = [0, 0x1_0000, 0x2_0000, 0x3_0000][target as usize];
    if xp & 0x3_0000 < cap_code {
        mask(p, 0x8c1c0, 0x3_0000, cap_code);
    }
    // LnkCtl2 target link speed (gk104_pcie_set_lnkctl_speed)
    let lnkctl2 = cap + 0x30;
    if p.rd32(CFG + lnkctl2) & 0x3 < target {
        mask(p, CFG + lnkctl2, 0x3, target);
    }
    // the speed change itself (gk104_pcie_set_link_speed)
    let rate = [0x8_0000, 0x8_0000, 0x4_0000, 0x0][target as usize];
    mask(p, 0x8c040, 0xc_0000, rate);
    mask(p, 0x8c040, 0x1, 0x1);
    let mut after = before;
    for _ in 0..200 {
        p.delay_us(1000);
        after = link_status(p, cap).0;
        if after == target {
            break;
        }
    }
    let width = link_status(p, cap).1;
    Some(LinkChange { before, after, width, target })
}
