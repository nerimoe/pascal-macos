//! Lossless colour and depth compression: the compression bit cache (CBC) of the L2 slices.
//!
//! A large page whose PTE has a compressible kind names a "comptag line". The line says for each block of the
//! page how far it is compressed, so ROPs, texture units and copy engines move fewer bytes for it. The lines live
//! in a VRAM area that only firmware may point the hardware to: `Pmu::write_cbc_base`. Compression saves
//! bandwidth, not memory.
//!
//! The 580 firmware takes one base per power-up (0xe2ac bit 0 locks it until the PMU unloads) and refuses one that
//! lies less than 384 MiB below the write-protected region, whatever the real size: the storage must be low in VRAM.
//!
//! Lines map 1:1 to 64 KiB of VRAM, like RM and nouveau. Register use follows nouveau's ltc/gm107.c and nvgpu's
//! ltc_gm20b.c and ltc_gp10b.c (MIT).

use crate::gpu::{wait, Gpu, GpuError, Result, BIG};
use crate::platform::Platform;

const BASE: u32 = 0x17e278;
const CTRL: u32 = 0x17e26c;
const FIRST: u32 = 0x17e270;
const LAST: u32 = 0x17e274;
const PARAM: u32 = 0x17e280;
const PARAM2: u32 = 0x17e3f4;
/// Lock state of BASE.
const LOCK: u32 = 0xe2ac;
/// What the firmware wants free between the base and the protected region.
pub const WPR_DISTANCE: u64 = 0x1800_0000;
const BASE_MASK: u32 = 0x03ff_ffff;
const BASE_SHIFT: u32 = 11;
/// Lines per clear command, as nvgpu: the PMU shares the unit.
const CLEAR_STEP: u32 = 0x4000;
const MAX_LINE: u64 = 0x3_ffff;

/// From RM's base on this MX250 (0x7fbe0) to the protected region.
const RM_LEN: u64 = 0x26_0000;

const CLEAN: u32 = 1;
const INVALIDATE: u32 = 2;
const CLEAR: u32 = 4;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cbc {
    store: u64,
    len: u64,
    /// What the firmware writes to the base register.
    pub base: u32,
    /// Lines 1..lines are in use; line 0 means "not compressed" in a PTE.
    pub lines: u32,
    slices: (u32, u32),
}

/// Size of the line storage, from the two parameter registers.
fn store_len(lines: u64, param: u32, param2: u32, ltcs: u32) -> Option<u64> {
    let (slices, line_bytes, gobs) = (u64::from(param >> 28), 512u64 << ((param >> 24) & 0xf), u64::from(param2 & 0xffff));
    if slices == 0 || gobs == 0 || ltcs == 0 || crate::regs::is_priv_error(param2) { return None; }
    Some((lines * gobs).next_multiple_of(line_bytes) * slices * u64::from(ltcs))
}

/// The kind a page has without compression (nouveau gm200_mmu_kind), or `None` if `kind` is not a compressible one.
pub fn plain_kind(kind: u8) -> Option<u8> {
    Some(match kind {
        0x02..=0x05 | 0x07..=0x0a => 0x01,
        0x17..=0x1a => 0x11,
        0x51..=0x54 => 0x46,
        0x86..=0x89 => 0x7b,
        0xce..=0xd1 => 0xc3,
        0xcc | 0xcd | 0xd8 | 0xdb | 0xdd | 0xdf | 0xe0 | 0xe2..=0xe6 | 0xe9 | 0xeb | 0xed | 0xee | 0xf0..=0xfb => 0xfe,
        _ => return None,
    })
}

/// PTE bits naming the line of the 64 KiB at `pa`; the hardware adds the offset inside a 2 MiB page.
pub fn line_bits(pa: u64) -> u64 {
    (1 + pa / BIG) << 36
}

impl Cbc {
    #[cfg(test)]
    pub fn test() -> Self { Self { store: 0, len: 0, base: 1, lines: 32769, slices: (0, 0) } }

    /// Reserves the storage; `wpr` is where the protected region starts. `None` when the chip reports parameters this code does not know.
    pub fn new<P: Platform + ?Sized>(g: &mut Gpu<'_, P>, wpr: u64) -> Result<Option<Self>> {
        let (param, param2, ltcs) = (g.rd(PARAM), g.rd(PARAM2), g.rd(0x12006c));
        let lines = 1 + g.vram_size / BIG;
        g.p.log(format_args!("compression: params {param:#x} {param2:#x}, {ltcs} LTCs, base {:#x} lock {:#x} mask {:#x}, ctrl {:#x}, MMU {:#x}",
            g.rd(BASE), g.rd(LOCK), g.rd(0xe2b4), g.rd(CTRL), g.rd(0x100c80)));
        if [param, ltcs].into_iter().any(crate::regs::is_priv_error) || ltcs > 8 || param >> 28 > 4 || lines > MAX_LINE {
            return Ok(None);
        }
        // One storage must hold a line for every 64 KiB. Never less than RM reserves for these 2 GiB.
        let known = if g.vram_size == 2 << 30 { Some(RM_LEN) } else { None };
        let Some(len) = store_len(lines, param, param2, ltcs).filter(|&n| n <= 16 << 20).max(known) else { return Ok(None) };
        let align = u64::from(ltcs) << BASE_SHIFT;
        let len = (len + align).next_multiple_of(BIG);
        let store = g.valloc_low(len, BIG)?;
        let base = store.div_ceil(align);
        if base == 0 || base > u64::from(BASE_MASK) || store + WPR_DISTANCE + align > wpr {
            g.vfree(store, len, BIG);
            return Ok(None);
        }
        Ok(Some(Self { store, len, base: base as u32, lines: lines as u32, slices: (ltcs, param >> 28) }))
    }

    pub fn free<P: Platform + ?Sized>(self, g: &mut Gpu<'_, P>) {
        g.vfree(self.store, self.len, BIG)
    }

    pub fn log<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>) {
        g.p.log(format_args!("compression: on, {} lines, {} KiB at {:#x}, base {:#x}, {} LTCs with {} slices", self.lines, self.len >> 10,
            self.store, self.base, self.slices.0, self.slices.1));
    }

    /// The register took the firmware's write. If the CPU may not read it, the firmware's word has to do.
    pub fn check_base<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>) -> Result<()> {
        let v = g.rd(BASE);
        if !crate::regs::is_priv_error(v) && v & BASE_MASK != self.base { return Err(GpuError::Gr("compression base", v)); }
        Ok(())
    }

    /// Logs and acknowledges L2 slice interrupts: a wrong line or kind shows up there.
    pub fn report<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>) {
        let pending = g.rd(0x1c0);
        if crate::regs::is_priv_error(pending) { return; }
        for ltc in (0..self.slices.0).filter(|l| pending & (1 << l) != 0) {
            for slice in 0..self.slices.1 {
                let r = 0x14040c + ltc * 0x2000 + slice * 0x200;
                let v = g.rd(r);
                if v & 0xffff != 0 { g.p.log(format_args!("L2 interrupt: LTC {ltc} slice {slice}: {v:#x}")); }
                g.wr(r, v);
            }
        }
    }

    fn command<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>, op: u32) -> Result<()> {
        g.mask(CTRL, 0, op);
        for ltc in 0..self.slices.0 {
            for slice in 0..self.slices.1 {
                let r = 0x14046c + ltc * 0x2000 + slice * 0x200;
                wait(g.p, "compression command", 200, || {
                    let v = g.rd(r);
                    v & op == 0 && !crate::regs::is_priv_error(v)
                })?;
            }
        }
        Ok(())
    }

    /// Marks lines `first..=last` "not compressed".
    fn clear_lines<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>, first: u32, last: u32) -> Result<()> {
        let mut at = first;
        while at <= last {
            let end = (at + CLEAR_STEP - 1).min(last);
            g.wr(FIRST, at);
            g.wr(LAST, end);
            self.command(g, CLEAR)?;
            at = end + 1;
        }
        Ok(())
    }

    pub fn clear_all<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>) -> Result<()> {
        self.clear_lines(g, 0, self.lines - 1)
    }

    /// Clears the lines of the whole 64 KiB blocks in a new allocation. Only those can be mapped compressed.
    pub fn clear_range<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>, addr: u64, len: u64) -> Result<()> {
        let (first, end) = (addr.div_ceil(BIG), (addr + len) / BIG);
        if first >= end { return Ok(()); }
        self.clear_lines(g, 1 + first as u32, end as u32)
    }

    /// Writes cached lines to the storage: afterwards VRAM alone holds everything (sleep backup).
    pub fn clean<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>) -> Result<()> {
        self.command(g, CLEAN)
    }

    /// Drops cached lines after the storage was rewritten.
    pub fn invalidate<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>) -> Result<()> {
        self.command(g, INVALIDATE)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn storage_of_this_card_fits_what_rm_reserves() {
        // RM's region on this MX250: base 0x7fbe0 << 11 over 2 LTCs up to the WPR at 0x7fe40000.
        let rm = 0x7fe4_0000 - (0x7_fbe0u64 << BASE_SHIFT) * 2;
        assert_eq!(rm, RM_LEN);
        // Parameters as nvgpu documents them for gp10x: 2 slices, 2 KiB lines.
        let len = store_len(1 + 0x8000_0000 / BIG, 0x2200_0000, 16, 2).unwrap();
        assert_eq!(len, (32769u64 * 16).next_multiple_of(2048) * 4);
        assert!(len <= rm);
        assert_eq!(store_len(1, 0, 16, 2), None);
        assert_eq!(store_len(1, 0x2200_0000, 0, 2), None);
    }

    #[test]
    fn plain_kinds_are_not_compressible_themselves() {
        for k in 0..=255u8 {
            if let Some(p) = plain_kind(k) { assert_eq!(plain_kind(p), None, "{k:#x}"); }
        }
        for k in [0x00, 0x01, 0x11, 0x46, 0x7b, 0xc3, 0xfe] { assert_eq!(plain_kind(k), None); }
        for (k, p) in [(0xd8, 0xfe), (0xdb, 0xfe), (0xe6, 0xfe), (0x86, 0x7b), (0xce, 0xc3), (0x17, 0x11), (0x02, 0x01)] {
            assert_eq!(plain_kind(k), Some(p));
        }
    }

    #[test]
    fn line_zero_is_never_used_and_the_last_page_fits() {
        assert_eq!(line_bits(0) >> 36, 1);
        assert_eq!(line_bits(0x7fff_0000) >> 36, 32768);
    }
}
