//! GP108 core bring-up after devinit: MC, FB, BAR1, GPU page tables, PFIFO,
//! a channel, and a copy-engine test. Follows docs/spec/gp108-core-to-ce.md,
//! which cites the nouveau functions each step mirrors.

use core::cell::Cell;

use crate::alloc::{Range, RangeAlloc, StaticCell};
use crate::platform::{DmaBuf, Platform};
use crate::push::Push;
use crate::regs;
use crate::top::{Kind, Top};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GpuError {
    NotPosted,
    Fw(crate::fw::FwError),
    Falcon(crate::falcon::FalconError),
    Acr(&'static str, u32),
    Sec2(&'static str, u32),
    Gr(&'static str, u32),
    OutOfVram,
    OutOfSysmem,
    NoBar1,
    Timeout(&'static str, u32),
    NoEngine(&'static str),
    Fifo(u32),
}

pub type Result<T> = core::result::Result<T, GpuError>;

impl From<crate::fw::FwError> for GpuError {
    fn from(e: crate::fw::FwError) -> Self {
        GpuError::Fw(e)
    }
}

impl From<crate::falcon::FalconError> for GpuError {
    fn from(e: crate::falcon::FalconError) -> Self {
        GpuError::Falcon(e)
    }
}

/// VRAM nouveau leaves alone: 256 KiB at the bottom (VGA), 1 MiB at the top (VBIOS).
const VRAM_HEAD: u64 = 0x40000;
const VRAM_TAIL: u64 = 0x100000;

static VRAM_RANGES: StaticCell<[Range; 4096]> = StaticCell::new([Range { start: 0, len: 0 }; 4096]);

pub struct Gpu<'a, P: Platform + ?Sized> {
    pub p: &'a P,
    pub vram_size: u64,
    pub top: Top,
    vram: RangeAlloc,
    window: Cell<u64>,
    faults: Cell<[Option<FifoFault>; 8]>,
    /// Set once compression works; without it compressible kinds are mapped as their plain ones.
    pub cbc: Option<crate::cbc::Cbc>,
    /// A compressed page was unmapped and the L2 may still hold blocks of it; see `retire_compressed`.
    stale: Cell<bool>,
}

pub fn wait<P: Platform + ?Sized>(p: &P, what: &'static str, ms: u32, mut cond: impl FnMut() -> bool) -> Result<()> {
    for i in 0..ms * 10 {
        if cond() {
            return Ok(());
        }
        if i < 100 { p.delay_us(10) } else { p.delay_us(100) }
    }
    if cond() { Ok(()) } else { Err(GpuError::Timeout(what, ms)) }
}

#[cfg(test)]
mod flush_tests {
    use super::*;
    use crate::io::{Env, Mmio, PciConfig};
    use crate::vbios::MmioWrite;
    use std::cell::RefCell;

    struct Flush {
        stuck: u32,
        value: u32,
        writes: RefCell<std::vec::Vec<(u32, u32)>>,
    }
    impl Mmio for Flush {
        fn rd32(&self, off: u32) -> u32 {
            assert!(self.writes.borrow().iter().any(|&(r, _)| r == off));
            if off == self.stuck { self.value } else { 0 }
        }
        fn len(&self) -> u64 { 16 << 20 }
    }
    impl MmioWrite for Flush {
        fn wr32(&self, off: u32, value: u32) { self.writes.borrow_mut().push((off, value)); }
    }
    impl Env for Flush {
        fn sleep_ms(&self, _: u32) {}
        fn log(&self, _: core::fmt::Arguments<'_>) {}
    }
    impl PciConfig for Flush { fn read32(&self, _: u16) -> u32 { panic!("unexpected PCI read") } }
    impl Platform for Flush {
        fn cfg_wr32(&self, _: u16, _: u32) { panic!("unexpected PCI write") }
        fn dma_alloc(&self, _: usize) -> Option<DmaBuf> { panic!("flush must not allocate") }
        unsafe fn dma_free(&self, _: DmaBuf) -> bool { panic!("flush must not free") }
    }

    #[test]
    fn flush_failure_blocks_the_next_stage() {
        for (stuck, value) in [(0, 0), (0x70000, 2), (0x70010, 2),
            (0x70000, 0xbad0_da00), (0x70010, 0xbad0_da00), (0x70010, 0xbadf_5040)] {
            let p = Flush { stuck, value, writes: RefCell::new(std::vec::Vec::new()) };
            let ranges = std::boxed::Box::leak(std::boxed::Box::new([Range { start: 0, len: 0 }]));
            let g = Gpu { p: &p, vram_size: 0, top: Top { entries: [None; 16], count: 0 },
                vram: RangeAlloc::new(ranges, 0, 0), window: Cell::new(u64::MAX), faults: Cell::new([None; 8]), cbc: None, stale: Cell::new(false) };
            let result = g.flush_vram();
            if stuck == 0x70000 {
                assert_eq!(result, Err(GpuError::Timeout("VRAM BAR flush", 2000)));
                assert_eq!(*p.writes.borrow(), [(0x70000, 1)]);
            } else {
                assert_eq!(*p.writes.borrow(), [(0x70000, 1), (0x70010, 1)]);
                assert_eq!(result, if stuck == 0 { Ok(()) } else { Err(GpuError::Timeout("VRAM L2 flush", 2000)) });
            }
        }
    }
}

impl<'a, P: Platform + ?Sized> Gpu<'a, P> {
    pub fn new(p: &'a P) -> Result<Self> {
        if p.rd32(regs::DEVINIT_STATUS) & regs::DEVINIT_STATUS_DONE == 0 {
            return Err(GpuError::NotPosted);
        }
        let vram_size = regs::vidmem_size(p.rd32(regs::FB_MMU_LOCAL_MEMORY_RANGE));
        Ok(Self {
            p,
            vram_size,
            top: Top::parse(p),
            // one Gpu at a time owns the VRAM table (single-GPU driver / harness)
            vram: RangeAlloc::new(unsafe { VRAM_RANGES.get_mut() }, VRAM_HEAD, vram_size - VRAM_HEAD - VRAM_TAIL),
            window: Cell::new(u64::MAX),
            faults: Cell::new([None; 8]),
            cbc: None,
            stale: Cell::new(false),
        })
    }

    pub fn rd(&self, r: u32) -> u32 {
        self.p.rd32(r)
    }

    fn record(&self, f: FifoFault) {
        let mut q = self.faults.get();
        if let Some(slot) = q.iter_mut().find(|s| s.is_none()) {
            *slot = Some(f);
        }
        self.faults.set(q);
    }

    /// Faults seen by `fifo_intr` since the last call.
    pub fn take_faults(&self) -> [Option<FifoFault>; 8] {
        self.faults.replace([None; 8])
    }
    pub fn wr(&self, r: u32, v: u32) {
        self.p.wr32(r, v)
    }
    pub fn mask(&self, r: u32, m: u32, v: u32) -> u32 {
        let o = self.p.rd32(r);
        self.p.wr32(r, (o & !m) | v);
        o
    }

    // ---- VRAM through PRAMIN ----

    fn pramin(&self, addr: u64) -> u32 {
        let base = addr & !0xf_ffff;
        if self.window.get() != base {
            self.wr(0x1700, (base >> 16) as u32);
            self.window.set(base);
        }
        0x700000 + (addr & 0xf_ffff) as u32
    }
    /// A power parent may have changed the hardware PRAMIN window while asleep.
    pub fn invalidate_pramin(&self) { self.window.set(u64::MAX); }

    /// Drain CPU aperture writes before cleaning dirty L2 lines (gf100_ltc_flush).
    pub fn flush_vram(&self) -> Result<()> {
        for (reg, mask, name) in [(0x70000, 2, "VRAM BAR flush"), (0x70010, 3, "VRAM L2 flush")] {
            self.wr(reg, 1);
            wait(self.p, name, 2000, || {
                let v = self.rd(reg);
                v & mask == 0 && v != 0xbad0_da00 && !regs::is_priv_error(v)
            })?;
        }
        Ok(())
    }

    /// Writes back and drops every L2 line. Afterwards the L2 no longer holds blocks in a compressed form that a
    /// different mapping of the same memory (or a physical access) would misread.
    pub fn flush_l2(&self) -> Result<()> {
        self.flush_vram()?;
        self.wr(0x70004, 1);
        wait(self.p, "VRAM L2 invalidate", 2000, || {
            let v = self.rd(0x70004);
            v & 3 == 0 && !regs::is_priv_error(v)
        })
    }

    /// `pte` is about to be removed.
    fn retire(&self, pte: u64) {
        if pte & 1 != 0 && crate::cbc::plain_kind((pte >> 56) as u8).is_some() { self.stale.set(true); }
    }

    /// Call after the TLB flush that follows unmapping: memory that was compressed leaves the L2 before its next use.
    pub fn retire_compressed(&self) -> Result<()> {
        if self.stale.replace(false) { self.flush_l2()?; }
        Ok(())
    }

    pub fn vrd(&self, addr: u64) -> u32 {
        let o = self.pramin(addr);
        self.rd(o)
    }
    pub fn vwr(&self, addr: u64, v: u32) {
        let o = self.pramin(addr);
        self.wr(o, v)
    }
    pub fn vwr64(&self, addr: u64, v: u64) {
        self.vwr(addr, v as u32);
        self.vwr(addr + 4, (v >> 32) as u32);
    }
    pub fn vrd64(&self, addr: u64) -> u64 {
        u64::from(self.vrd(addr)) | (u64::from(self.vrd(addr + 4)) << 32)
    }
    pub fn vzero(&self, addr: u64, len: u64) {
        let mut a = addr;
        while a < addr + len {
            self.vwr(a, 0);
            a += 4;
        }
    }
    /// Copies bytes into VRAM; `addr` must be 4-byte aligned.
    pub fn vwrite(&self, addr: u64, data: &[u8]) {
        for (i, c) in data.chunks(4).enumerate() {
            let mut b = [0u8; 4];
            b[..c.len()].copy_from_slice(c);
            self.vwr(addr + 4 * i as u64, u32::from_le_bytes(b));
        }
    }
    pub fn vread(&self, addr: u64, out: &mut [u8]) {
        for (i, c) in out.chunks_mut(4).enumerate() {
            let v = self.vrd(addr + 4 * i as u64).to_le_bytes();
            let n = c.len();
            c.copy_from_slice(&v[..n]);
        }
    }

    pub fn valloc(&mut self, len: u64, align: u64) -> Result<u64> {
        let a = self.vram.alloc(len, align).ok_or(GpuError::OutOfVram)?;
        self.vzero(a, len);
        Ok(a)
    }
    /// Not zeroed. Large allocations start on a large-page boundary when one is free; `vfree` takes the same `align`.
    /// Those of 2 MiB and more come from the top: below small ones that outlive them, they left holes nothing large fits.
    pub fn valloc_user(&mut self, len: u64, align: u64) -> Result<u64> {
        let len = len.next_multiple_of(align);
        for place in [HUGE, BIG] {
            if len >= place && align < place {
                let a = if place == HUGE { self.vram.alloc_top_at(len, place) } else { self.vram.alloc_at(len, place) };
                if let Some(a) = a { return Ok(a); }
            }
        }
        self.vram.alloc_at(len, align).ok_or(GpuError::OutOfVram)
    }
    /// Not zeroed, from the bottom of VRAM whatever the size.
    pub fn valloc_low(&mut self, len: u64, align: u64) -> Result<u64> {
        self.vram.alloc_at(len, align).ok_or(GpuError::OutOfVram)
    }
    /// Top-down allocation, zeroed (nouveau instmem placement).
    pub fn valloc_top(&mut self, len: u64, align: u64) -> Result<u64> {
        let a = self.vram.alloc_top(len, align).ok_or(GpuError::OutOfVram)?;
        self.vzero(a, len);
        Ok(a)
    }

    pub fn vram_free(&self) -> u64 {
        self.vram.free_bytes()
    }

    /// Free runs of whole 2 MiB pages: the largest, and the sum of all.
    pub fn vram_runs(&self) -> (u64, u64) {
        self.vram.runs(HUGE)
    }

    pub(crate) fn allocated_vram(&self) -> impl Iterator<Item = Range> + '_ {
        self.vram.allocated(VRAM_HEAD, self.vram_size - VRAM_TAIL)
    }

    pub fn vfree(&mut self, addr: u64, len: u64, align: u64) {
        self.vram.free(addr, len, align)
    }
    pub fn dma(&self, len: usize) -> Result<DmaBuf> {
        let b = self.p.dma_alloc(len).ok_or(GpuError::OutOfSysmem)?;
        b.fill(0);
        Ok(b)
    }

    // ---- MC ----

    /// Pulse the PMC_ENABLE bit(s) (nvkm_mc_reset).
    pub fn mc_reset(&self, m: u32) {
        self.mask(0x200, m, 0);
        self.mask(0x200, m, m);
        self.rd(0x200);
    }

}

// ---------------------------------------------------------------- MMU / VMM

/// A gp100 "VER2" address space whose page tables live in VRAM.
#[derive(Clone, Copy, Debug)]
pub struct Vmm {
    pub pdb: u64,
    /// BAR VMMs are flushed with HUB_ONLY.
    pub hub_only: bool,
}

pub const PTE_SYS: u64 = 0xd; // VALID | APER=SYS_COH | VOL
pub const PTE_VRAM: u64 = 0x1;
const PDE_VRAM: u64 = 0x2; // APER=VRAM (PDE encoding)

fn pde_child(pde: u64) -> u64 {
    (pde & !0xff) << 4
}

/// The page table a directory entry points to; `None` for an empty entry or a 2 MiB page.
fn table(pde: u64) -> Option<u64> {
    (pde & 1 == 0 && (pde >> 1) & 3 != 0).then(|| pde_child(pde))
}

pub const HUGE: u64 = 0x20_0000;
pub const BIG: u64 = 0x1_0000;

/// A large page's entry as the first of the 4 KiB entries that replace it: those cannot be compressed.
fn small_pte(pte: u64) -> u64 {
    match crate::cbc::plain_kind((pte >> 56) as u8) {
        Some(plain) => (pte & 0xf_ffff_ffff) | (u64::from(plain) << 56),
        None => pte,
    }
}

/// Splits a range at multiples of `size`.
fn blocks(va: u64, len: u64, size: u64) -> impl Iterator<Item = (u64, u64)> {
    let (mut at, end) = (va, va + len);
    core::iter::from_fn(move || {
        let n = ((at / size + 1) * size).min(end) - at;
        let r = (at, n);
        at += n;
        (n != 0).then_some(r)
    })
}

impl Vmm {
    pub fn new<P: Platform + ?Sized>(g: &mut Gpu<'_, P>, hub_only: bool) -> Result<Self> {
        Ok(Self { pdb: g.valloc(0x1000, 0x1000)?, hub_only })
    }

    fn child<P: Platform + ?Sized>(g: &mut Gpu<'_, P>, entry: u64) -> Result<u64> {
        if let Some(t) = table(g.vrd64(entry)) {
            return Ok(t);
        }
        let t = g.valloc(0x1000, 0x1000)?;
        g.vwr64(entry, (t >> 4) | PDE_VRAM);
        Ok(t)
    }

    /// Address of the PD0 entry covering the 2 MiB around `va`, creating tables on the way.
    fn pd0_entry<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, va: u64) -> Result<u64> {
        let pd2 = Self::child(g, self.pdb + ((va >> 47) & 3) * 8)?;
        let pd1 = Self::child(g, pd2 + ((va >> 38) & 0x1ff) * 8)?;
        let pd0 = Self::child(g, pd1 + ((va >> 29) & 0x1ff) * 8)?;
        Ok(pd0 + ((va >> 21) & 0xff) * 16)
    }

    fn find_pd0_entry<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>, va: u64) -> Option<u64> {
        let get = |e: u64| table(g.vrd64(e));
        let pd2 = get(self.pdb + ((va >> 47) & 3) * 8)?;
        let pd1 = get(pd2 + ((va >> 38) & 0x1ff) * 8)?;
        let pd0 = get(pd1 + ((va >> 29) & 0x1ff) * 8)?;
        Some(pd0 + ((va >> 21) & 0xff) * 16)
    }

    /// Address of the 4 KiB PTE slot for `va`, creating tables on the way.
    fn pte_slot<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, va: u64) -> Result<u64> {
        let e = self.pd0_entry(g, va)?;
        Ok(Self::child(g, e + 8)? + ((va >> 12) & 0x1ff) * 8)
    }

    /// Maps `len` bytes at `va` to VRAM (`sys == false`) or system memory.
    pub fn map<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, va: u64, addr: u64, len: u64, sys: bool) -> Result<()> {
        self.map_flags(g, va, addr, len, sys, false)
    }

    /// As `map`; `privileged` sets PTE bit 5 (GR context buffers).
    pub fn map_flags<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, va: u64, addr: u64, len: u64, sys: bool, privileged: bool) -> Result<()> {
        let flags = if sys { PTE_SYS } else { PTE_VRAM } | if privileged { 1 << 5 } else { 0 };
        self.map_small(g, va, len, flags, |o| addr + o)?;
        self.invalidate(g)
    }

    /// Maps 4 KiB pages at `va` from a list of page addresses, with a PTE kind.
    /// Does not flush; call `invalidate` after a batch.
    pub fn map_pages<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, va: u64, pages: &[u64], sys: bool, kind: u8) -> Result<()> {
        // 4 KiB pages cannot be compressed.
        let kind = crate::cbc::plain_kind(kind).unwrap_or(kind);
        let flags = if sys { PTE_SYS } else { PTE_VRAM } | (u64::from(kind) << 56);
        self.map_small(g, va, pages.len() as u64 * 0x1000, flags, |o| pages[(o >> 12) as usize])
    }

    fn map_small<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, va: u64, len: u64, flags: u64, page: impl Fn(u64) -> u64) -> Result<()> {
        for (at, n) in blocks(va, len, HUGE) {
            let e = self.pd0_entry(g, at)?;
            self.split(g, e, at, n)?;
            let spt = Self::child(g, e + 8)?;
            for o in (0..n).step_by(0x1000) {
                g.vwr64(spt + (((at + o) >> 12) & 0x1ff) * 8, (page(at - va + o) >> 4) | flags);
            }
        }
        Ok(())
    }

    /// Maps contiguous VRAM with the largest pages its alignment allows (2 MiB, 64 KiB, 4 KiB). Does not flush.
    /// Without large pages the GPU's TLBs cover only a few MiB. A compressible `kind` applies to the large pages when
    /// compression is on; the rest gets the plain kind, which the hardware allows within one image.
    pub fn map_vram<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, va: u64, addr: u64, len: u64, kind: u8) -> Result<()> {
        let plain = crate::cbc::plain_kind(kind);
        let flags = PTE_VRAM | (u64::from(plain.unwrap_or(kind)) << 56);
        let compressed = plain.is_some() && g.cbc.is_some();
        let large = |pa: u64| if compressed { (pa >> 4) | PTE_VRAM | (u64::from(kind) << 56) | crate::cbc::line_bits(pa) } else { (pa >> 4) | flags };
        for (at, n) in blocks(va, len, HUGE) {
            let pa = addr + (at - va);
            if n == HUGE && pa % HUGE == 0 {
                let e = self.pd0_entry(g, at)?;
                let old = [g.vrd64(e), g.vrd64(e + 8)];
                g.retire(old[0]);
                g.vwr64(e + 8, 0);
                g.vwr64(e, large(pa));
                let old = [table(old[0]), table(old[1])];
                if let Some(lpt) = old[0] { for i in 0..32 { g.retire(g.vrd64(lpt + i * 8)); } }
                if old != [None; 2] {
                    self.invalidate(g)?; // the MMU may still walk the old tables
                    for t in old.into_iter().flatten() { g.vfree(t, 0x1000, 0x1000); }
                }
                continue;
            }
            for (at, n) in blocks(at, n, BIG) {
                let pa = addr + (at - va);
                if n < BIG || pa % BIG != 0 {
                    self.map_small(g, at, n, flags, |o| pa + o)?;
                    continue;
                }
                let e = self.pd0_entry(g, at)?;
                self.split(g, e, at, n)?;
                let lpt = Self::child(g, e)?;
                g.vwr64(lpt + ((at >> 16) & 0x1f) * 8, large(pa));
            }
        }
        Ok(())
    }

    /// Makes `[va, va + len)` inside one 2 MiB block safe to change piecewise: a 2 MiB page becomes 4 KiB ones, and
    /// so does a 64 KiB page that the range covers partly. One that it covers fully is dropped. After this the
    /// 64 KiB entries of the range are empty, and empty ones make the MMU use the 4 KiB table.
    /// What stays mapped of a compressed page loses its contents: Mesa maps and unmaps compressed images whole.
    fn split<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, e: u64, va: u64, len: u64) -> Result<()> {
        let low = g.vrd64(e);
        if low & 1 != 0 {
            let t = g.valloc(0x1000, 0x1000)?;
            g.retire(low);
            let low = small_pte(low);
            for i in 0..512 { g.vwr64(t + i * 8, low + ((i << 12) >> 4)); }
            g.vwr64(e, 0);
            g.vwr64(e + 8, (t >> 4) | PDE_VRAM);
            return Ok(());
        }
        let Some(lpt) = table(low) else { return Ok(()) };
        for (at, n) in blocks(va, len, BIG) {
            let slot = lpt + ((at >> 16) & 0x1f) * 8;
            let pte = g.vrd64(slot);
            if pte & 1 == 0 { continue; }
            g.retire(pte);
            if n < BIG {
                let spt = Self::child(g, e + 8)? + ((at >> 16) & 0x1f) * 128;
                let pte = small_pte(pte);
                for i in 0..16 { g.vwr64(spt + i * 8, pte + ((i << 12) >> 4)); }
            }
            g.vwr64(slot, 0);
        }
        Ok(())
    }

    /// Clears PTEs; no flush. Allocates only to split a large page that stays mapped in part.
    pub fn clear<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, va: u64, len: u64) -> Result<()> {
        for (at, n) in blocks(va, len, HUGE) {
            let Some(e) = self.find_pd0_entry(g, at) else { continue };
            let low = g.vrd64(e);
            if n == HUGE && low & 1 != 0 {
                g.retire(low);
                g.vwr64(e, 0);
                continue;
            }
            self.split(g, e, at, n)?;
            let Some(spt) = table(g.vrd64(e + 8)) else { continue };
            for o in (0..n).step_by(0x1000) { g.vwr64(spt + (((at + o) >> 12) & 0x1ff) * 8, 0); }
        }
        Ok(())
    }

    /// Frees every page table and the PDB.
    pub fn destroy<P: Platform + ?Sized>(self, g: &mut Gpu<'_, P>) {
        fn walk<P: Platform + ?Sized>(g: &mut Gpu<'_, P>, table: u64, level: u32) {
            // PD0 entries hold two tables, for 64 KiB and for 4 KiB pages.
            for i in 0..if level == 3 { 4 } else { 512 } {
                let Some(child) = self::table(g.vrd64(table + i * 8)) else { continue };
                if level > 0 { walk(g, child, level - 1); }
                g.vfree(child, 0x1000, 0x1000);
            }
        }
        walk(g, self.pdb, 3);
        g.vfree(self.pdb, 0x1000, 0x1000);
    }

    /// gf100_vmm_invalidate with gp100's 0x100cec high half.
    pub fn invalidate<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>) -> Result<()> {
        wait(g.p, "mmu flush slot", 2000, || g.rd(0x100c80) & 0x00ff_0000 != 0)?;
        let a = (self.pdb >> 12) << 4;
        g.wr(0x100cb8, a as u32);
        g.wr(0x100cec, (a >> 32) as u32);
        g.wr(0x100cbc, 0x8000_0000 | if self.hub_only { 0x5 } else { 0x1 });
        wait(g.p, "mmu flush", 2000, || g.rd(0x100c80) & 0x0000_8000 != 0)
    }

    /// Writes the page-directory fields of an instance block (gp100_vmm_join).
    pub fn join<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>, inst: u64, limit: u64) {
        let base = self.pdb | (1 << 10) | (1 << 11);
        g.vwr64(inst + 0x200, base);
        g.vwr64(inst + 0x208, limit - 1);
    }
}

#[cfg(test)]
mod vmm_tests {
    use super::*;
    use crate::io::{Env, Mmio, PciConfig};
    use crate::vbios::MmioWrite;
    use std::cell::RefCell;
    use std::collections::BTreeMap;

    #[derive(Default)]
    struct Vram { window: Cell<u32>, words: RefCell<BTreeMap<u64, u32>> }
    impl Vram {
        fn at(&self, r: u32) -> u64 { (u64::from(self.window.get()) << 16) + u64::from(r - 0x700000) }
    }
    impl Mmio for Vram {
        fn rd32(&self, r: u32) -> u32 {
            match r {
                0x100c80 => 0x00ff_8000,
                0x700000..=0x7fffff => *self.words.borrow().get(&self.at(r)).unwrap_or(&0),
                _ => 0,
            }
        }
        fn len(&self) -> u64 { 0 }
    }
    impl MmioWrite for Vram {
        fn wr32(&self, r: u32, v: u32) {
            match r {
                0x1700 => self.window.set(v),
                0x700000..=0x7fffff => { self.words.borrow_mut().insert(self.at(r), v); }
                _ => {}
            }
        }
    }
    impl Env for Vram { fn sleep_ms(&self, _: u32) {} fn log(&self, _: core::fmt::Arguments<'_>) {} }
    impl PciConfig for Vram { fn read32(&self, _: u16) -> u32 { 0 } }
    impl Platform for Vram {
        fn cfg_wr32(&self, _: u16, _: u32) {}
        fn dma_alloc(&self, _: usize) -> Option<DmaBuf> { None }
        unsafe fn dma_free(&self, _: DmaBuf) -> bool { true }
    }

    /// What the MMU does: 2 MiB page, then a valid 64 KiB entry, then the 4 KiB table.
    /// Returns the address and the kind; a compressed page must be a large one and name its own lines.
    fn translate(g: &Gpu<'_, Vram>, v: &Vmm, va: u64) -> Option<(u64, u64)> {
        let e = v.find_pd0_entry(g, va)?;
        let hit = |pte: u64, size: u64| (pte & 1 != 0).then(|| {
            let (page, kind) = ((pte & 0xf_ffff_ffff) >> 8 << 12, pte >> 56);
            let line = if crate::cbc::plain_kind(kind as u8).is_some() {
                assert!(size >= BIG && g.cbc.is_some());
                1 + page / BIG
            } else { 0 };
            assert_eq!((pte >> 36) & 0x3_ffff, line);
            (page + (va % size) / 0x1000 * 0x1000, kind)
        });
        let low = g.vrd64(e);
        hit(low, HUGE)
            .or_else(|| hit(g.vrd64(table(low)? + ((va >> 16) & 0x1f) * 8), BIG))
            .or_else(|| hit(g.vrd64(table(g.vrd64(e + 8))? + ((va >> 12) & 0x1ff) * 8), 0x1000))
    }

    #[test]
    fn large_pages_match_a_flat_model() {
        for cbc in [None, Some(crate::cbc::Cbc::test())] { flat_model(cbc); }
    }

    fn flat_model(cbc: Option<crate::cbc::Cbc>) {
        let p = Vram::default();
        let ranges = std::boxed::Box::leak(std::boxed::Box::new([Range { start: 0, len: 0 }; 4096]));
        let mut g = Gpu { p: &p, vram_size: 1 << 30, top: Top { entries: [None; 16], count: 0 },
            vram: RangeAlloc::new(ranges, 0x40000, 64 << 20), window: Cell::new(u64::MAX), faults: Cell::new([None; 8]), cbc: None, stale: Cell::new(false) };
        g.cbc = cbc;
        let mut packed = 0;
        let before = g.vram_free();
        let v = Vmm::new(&mut g, false).unwrap();
        const BASE: u64 = 0x7f_c000_0000 - 3 * HUGE; // crosses a PD0 boundary
        const PAGES: u64 = 6 * 512;
        let mut model = std::vec![None; PAGES as usize];
        let mut x = 1u64;
        let mut rnd = |n: u64| { x ^= x << 13; x ^= x >> 7; x ^= x << 17; x % n };
        let mut huge = 0;
        for step in 0..300 {
            let unit = [1, 16, 512][rnd(3) as usize];
            let start = rnd(PAGES / unit) * unit;
            let n = (1 + rnd(3 * unit)).next_multiple_of([1, unit][rnd(2) as usize]).min(PAGES - start);
            let (va, len) = (BASE + start * 0x1000, n * 0x1000);
            let pa = (0x1000_0000 + rnd(64) * HUGE) + [start % 512 * 0x1000, rnd(512) * 0x1000][rnd(2) as usize];
            let kind = rnd(2) * 0xdb;
            match rnd(4) {
                0 => { v.clear(&mut g, va, len).unwrap(); for i in start..start + n { model[i as usize] = None; } }
                1 => {
                    let pages: std::vec::Vec<u64> = (0..n).map(|i| pa + (i * 7 % n) * 0x1000).collect();
                    v.map_pages(&mut g, va, &pages, false, kind as u8).unwrap();
                    for i in 0..n { model[(start + i) as usize] = Some((pages[i as usize], kind)); }
                }
                _ => {
                    v.map_vram(&mut g, va, pa, len, kind as u8).unwrap();
                    for i in 0..n { model[(start + i) as usize] = Some((pa + i * 0x1000, kind)); }
                }
            }
            huge += (0..6).filter(|b| g.vrd64(v.find_pd0_entry(&g, BASE + b * HUGE).unwrap_or(0)) & 1 != 0).count();
            for i in 0..PAGES {
                let plain = |(pa, k): (u64, u64)| (pa, crate::cbc::plain_kind(k as u8).map_or(k, u64::from));
                let got = translate(&g, &v, BASE + i * 0x1000);
                packed += usize::from(got.is_some_and(|(_, k)| k == 0xdb));
                assert_eq!(got.map(plain), model[i as usize].map(plain), "step {step} page {i}");
            }
        }
        assert!(huge > 20);
        assert_eq!(packed > 1000, cbc.is_some());
        v.destroy(&mut g);
        assert_eq!(g.vram_free(), before);
    }

    #[test]
    fn user_allocations_start_on_large_pages_and_free_exactly() {
        let p = Vram::default();
        let ranges = std::boxed::Box::leak(std::boxed::Box::new([Range { start: 0, len: 0 }; 64]));
        let mut g = Gpu { p: &p, vram_size: 1 << 30, top: Top { entries: [None; 16], count: 0 },
            vram: RangeAlloc::new(ranges, 0x40000, 16 << 20), window: Cell::new(u64::MAX), faults: Cell::new([None; 8]), cbc: None, stale: Cell::new(false) };
        let before = g.vram_free();
        let sizes = [(0x3000, 0x1000), (HUGE + 0x3000, 0x1000), (0x18000, 0x1000), (5 * HUGE, 0x1000), (0x5000, 0x2000)];
        let at: std::vec::Vec<u64> = sizes.iter().map(|&(n, a)| g.valloc_user(n, a).unwrap()).collect();
        assert!(at[1] % HUGE == 0 && at[2] % BIG == 0 && at[3] % HUGE == 0 && at[4] % 0x2000 == 0);
        for (&(n, a), at) in sizes.iter().zip(at) { g.vfree(at, n, a); }
        assert_eq!(g.vram_free(), before);
        // Without an aligned hole an unaligned one will do.
        assert_eq!(g.valloc_user(before, 0x1000), Ok(0x40000));
    }
}

// ---------------------------------------------------------------- core init

#[derive(Clone, Copy, Debug)]
pub struct Core {
    pub bar1: Vmm,
    pub bar1_inst: u64,
    pub flush_page: u64,
    pub mmu_wr: u64,
    pub mmu_rd: u64,
    pub chid_nr: u32,
    pub runq_nr: u32,
    pub userd: u64,
    pub runlist_buf: u64,
    /// BAR1 instance block and page tables (USERD and copy window), the window's PTE page last.
    pub win_pages: [u64; 7],
}

/// BAR1 address and size of the burst-copy window; the size is what one PTE page maps.
pub const WIN_VA: u64 = 0x400_0000;
pub const WIN_LEN: u64 = 0x20_0000;

/// Moves VRAM through BAR1 for sleep backups. PRAMIN costs several microseconds per word on an idle GPU.
/// The PTE page is itself part of the backup: whenever it is read or written through the window it holds
/// the mapping of its own 2 MiB region, so a restore writes back exactly what is live.
pub struct Window<'g, 'a, P: Platform + ?Sized> {
    g: &'g Gpu<'a, P>,
    core: &'g Core,
    base: core::cell::Cell<u64>,
    pub burst: bool,
}

impl<'g, 'a, P: Platform + ?Sized> Window<'g, 'a, P> {
    pub fn new(g: &'g Gpu<'a, P>, core: &'g Core) -> Self {
        let burst = unsafe { g.p.window_copy(0, core::ptr::null_mut(), 0, false) };
        Self { g, core, base: core::cell::Cell::new(u64::MAX), burst }
    }
    fn copy(&self, addr: u64, cpu: *mut u8, len: usize, write: bool) -> Result<()> {
        let mut done = 0;
        while done < len {
            let a = addr + done as u64;
            let base = a & !(WIN_LEN - 1);
            if self.base.get() != base {
                if write { self.g.flush_vram()?; }
                for i in 0..WIN_LEN >> 12 {
                    self.g.vwr64(self.core.win_pages[6] + i * 8, ((base + (i << 12)) >> 4) | PTE_VRAM);
                }
                self.core.bar1.invalidate(self.g)?;
                self.base.set(base);
            }
            let n = (len - done).min((base + WIN_LEN - a) as usize);
            if !unsafe { self.g.p.window_copy((a - base) as u32, cpu.add(done), n, write) } {
                return Err(GpuError::Gr("VRAM window copy", a as u32));
            }
            done += n;
        }
        Ok(())
    }
    pub fn read(&self, addr: u64, out: &mut [u8]) -> Result<()> {
        if self.burst { return self.copy(addr, out.as_mut_ptr(), out.len(), false); }
        self.g.vread(addr, out);
        Ok(())
    }
    pub fn write(&self, addr: u64, data: &[u8]) -> Result<()> {
        if self.burst { return self.copy(addr, data.as_ptr() as *mut u8, data.len(), true); }
        self.g.vwrite(addr, data);
        Ok(())
    }
}

/// An async copy engine on channel 0. It moves sleep backups while all user channels are frozen, and clears new
/// user allocations while they run.
/// VRAM is addressed physically (the channel is privileged), system memory through a small address space.
#[derive(Clone, Copy)]
pub struct Mover {
    /// Instance block, runlist, PDB, PD2, PD1, PD0, PTE page. Rebuilt by every `start`, never backed up.
    region: u64,
    /// GPFIFO, push buffer, semaphore, then the bounce buffer.
    buf: DmaBuf,
}

/// A started `Mover`, at most one at a time; `stop` it before the GPU sleeps or its FIFO is reset.
pub struct Moving {
    m: Mover,
    ch: Channel,
    seq: u32,
}

impl Mover {
    pub const REGION_LEN: u64 = 0x7000;
    const VA: u64 = 0x20_0000;
    const PB: usize = 0x2000;
    const SEM: usize = 0x3000;
    const BOUNCE: usize = 0x10000;
    pub const MAX: usize = 0x10000;

    pub fn new<P: Platform + ?Sized>(g: &mut Gpu<'_, P>) -> Result<Self> {
        Ok(Self { region: g.valloc(Self::REGION_LEN, 0x1000)?, buf: g.dma(Self::BOUNCE + Self::MAX)? })
    }

    pub fn region(&self) -> (u64, u64) { (self.region, self.region + Self::REGION_LEN) }

    pub fn start<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, core: &Core) -> Result<Moving> {
        let (runlist, _) = g.async_ce().ok_or(GpuError::NoEngine("async CE"))?;
        let page = |i: u64| self.region + i * 0x1000;
        g.vzero(self.region, Self::REGION_LEN);
        // VA 0x200000: entry 1 of PD0 (small-page half), entry 0 everywhere above.
        for (slot, table) in [(page(2), page(3)), (page(3), page(4)), (page(4), page(5)), (page(5) + 16 + 8, page(6))] {
            g.vwr64(slot, (table >> 4) | PDE_VRAM);
        }
        for o in (0..self.buf.size as u64).step_by(0x1000) {
            g.vwr64(page(6) + (o >> 12) * 8, ((self.buf.iova + o) >> 4) | PTE_SYS);
        }
        let vmm = Vmm { pdb: page(2), hub_only: false };
        vmm.join(g, page(0), 1 << 49);
        g.flush_vram()?;
        vmm.invalidate(g)?;
        self.buf.wr32(Self::SEM, 0);
        let ch = g.channel_setup_prepared(core, 0, runlist, vmm, page(0), Self::VA, self.buf);
        for (i, w) in [(1 << 26) | (128 << 18) | (3 << 14) | 0x2000, 0, 0, (page(0) >> 12) as u32].into_iter().enumerate() {
            g.vwr(page(1) + i as u64 * 4, w);
        }
        let moving = Moving { m: *self, ch, seq: 0 };
        if let Err(e) = g.runlist_commit(page(1), runlist, 2) {
            let _ = moving.stop(g);
            return Err(e);
        }
        Ok(moving)
    }
}

impl Moving {
    pub fn inst(&self) -> u64 { self.m.region }
    fn copy<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, addr: u64, len: usize, write: bool) -> Result<()> {
        if len == 0 || len > Mover::MAX { return Err(GpuError::Gr("CE copy length", len as u32)); }
        let (sys, len) = (Mover::VA + Mover::BOUNCE as u64, len as u32);
        let (src, dst) = if write { (sys, addr) } else { (addr, sys) };
        self.launch(g, |p| {
            p.mthd(4, 0x400, &[(src >> 32) as u32, src as u32, (dst >> 32) as u32, dst as u32, len, len, len, 1])
                .mthd(4, 0x300, &[0x186 | if write { 0x2000 } else { 0x1000 }]);
        })
    }
    /// Zeroes VRAM; `addr` and `len` are multiples of 16.
    pub fn zero<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, addr: u64, len: u64) -> Result<()> {
        const STEP: u64 = 64 << 20;
        for o in (0..len).step_by(STEP as usize) {
            let (dst, n) = (addr + o, ((len - o).min(STEP) / 16) as u32);
            self.launch(g, |p| {
                // Remap: four 32-bit components per element, all constant A.
                p.mthd(4, 0x700, &[0, 0, 0x0303_4444])
                    .mthd(4, 0x408, &[(dst >> 32) as u32, dst as u32, n, n, n, 1])
                    .mthd(4, 0x300, &[0x2586]);
            })?;
        }
        Ok(())
    }
    /// Runs one launch, with physical addresses in local VRAM, and waits for it.
    fn launch<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, methods: impl Fn(&mut Push)) -> Result<()> {
        self.seq += 1;
        let sem = Mover::VA + Mover::SEM as u64;
        let mut words = [0u32; 32];
        let mut push = Push::new(&mut words);
        push.mthd(4, 0x0000, &[0xc1b5]).mthd(4, 0x260, &[0, 0]);
        methods(&mut push);
        push.mthd(0, 0x10, &[(sem >> 32) as u32, sem as u32, self.seq, 0x2]);
        for (i, w) in push.words().iter().enumerate() { self.m.buf.wr32(Mover::PB + i * 4, *w); }
        let ndw = push.len() as u32;
        g.submit(&mut self.ch, Mover::VA + Mover::PB as u64, ndw)?;
        wait(g.p, "copy engine", 500, || self.m.buf.rd32(Mover::SEM) == self.seq)
    }
    fn bounce(&self) -> *mut u8 { unsafe { self.m.buf.cpu.add(Mover::BOUNCE) } }

    pub fn read<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, addr: u64, out: &mut [u8]) -> Result<()> {
        self.copy(g, addr, out.len(), false)?;
        unsafe { core::ptr::copy_nonoverlapping(self.bounce(), out.as_mut_ptr(), out.len()) };
        Ok(())
    }
    pub fn write<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, addr: u64, data: &[u8]) -> Result<()> {
        if data.len() > Mover::MAX { return Err(GpuError::Gr("CE copy length", data.len() as u32)); }
        unsafe { core::ptr::copy_nonoverlapping(data.as_ptr(), self.bounce(), data.len()) };
        self.copy(g, addr, data.len(), true)
    }
    /// Takes the channel off the hardware again.
    pub fn stop<P: Platform + ?Sized>(self, g: &Gpu<'_, P>) -> Result<()> {
        g.mask(0x800004, 0x800, 0x800);
        g.wr(0x2634, 0x0100_0000);
        let preempted = wait(g.p, "CE backup preempt", 500, || g.rd(0x2634) & 0x0010_0000 == 0);
        let removed = g.runlist_commit(self.m.region + 0x1000, self.ch.runlist, 0);
        g.wr(0x800000, 0);
        preempted.and(removed)
    }
}

pub const USERD_STRIDE: u64 = 0x200;

impl<'a, P: Platform + ?Sized> Gpu<'a, P> {
    /// MC/FB/BAR1/PFIFO bring-up (spec §2.3 steps 2-11). Resets FIFO and the
    /// copy engines through PMC_ENABLE.
    pub fn core_init(&mut self) -> Result<Core> {
        let p = self.p;
        // interrupts off
        self.wr(0x180, 0xffff_ffff);
        self.wr(0x184, 0xffff_ffff);

        // FB preinit/oneinit
        let flush = self.dma(0x1000)?;
        self.wr(0x100c10, (flush.iova >> 8) as u32);
        let mmu_wr = self.valloc(0x20000, 0x1000)?;
        let mmu_rd = self.valloc(0x20000, 0x1000)?;
        self.core_reset_fb(flush.iova, mmu_wr, mmu_rd);

        // BAR1: its own VMM, instance block, enable
        let (_, bar1_len) = p.bar1().ok_or(GpuError::NoBar1)?;
        let bar1 = Vmm::new(self, true)?;
        let bar1_inst = self.valloc(0x1000, 0x1000)?;
        bar1.join(self, bar1_inst, bar1_len);

        // FIFO oneinit: USERD for every channel at BAR1 VA 0
        let chid_nr = self.rd(0x2008);
        let runq_nr = self.rd(0x2004) & 0xff;
        let userd_len = (u64::from(chid_nr) * USERD_STRIDE).next_multiple_of(0x1000);
        let userd = self.valloc(userd_len, 0x1000)?;
        bar1.map(self, 0, userd, userd_len, false)?;
        // Copy window: allocate its page tables now; Window points the PTEs at VRAM when needed.
        let pt = bar1.pte_slot(self, WIN_VA)?;
        let pd2 = pde_child(self.vrd64(bar1.pdb));
        let pd1 = pde_child(self.vrd64(pd2));
        let pd0 = pde_child(self.vrd64(pd1));
        let userd_pt = pde_child(self.vrd64(pd0 + 8));
        let win_pages = [bar1_inst, bar1.pdb, pd2, pd1, pd0, userd_pt, pt];
        let runlist_buf = self.valloc(0x2000, 0x1000)?;
        let core = Core { win_pages, bar1, bar1_inst, flush_page: flush.iova, mmu_wr, mmu_rd, chid_nr, runq_nr, userd, runlist_buf };
        self.core_bind_fifo(&core)?;
        p.log(format_args!(
            "core: VRAM {} MiB, {} channels, {} PBDMAs, BAR1 {} MiB inst {:#x} pdb {:#x}, USERD {:#x}",
            self.vram_size >> 20, chid_nr, runq_nr, bar1_len >> 20, bar1_inst, bar1.pdb, userd
        ));
        Ok(core)
    }

    /// Caller has re-posted the GPU and retained/restored every owned VRAM page.
    pub fn core_restore(&self, core: &Core) -> Result<()> {
        if regs::vidmem_size(self.rd(regs::FB_MMU_LOCAL_MEMORY_RANGE)) != self.vram_size
            || self.rd(0x2008) != core.chid_nr || self.rd(0x2004) & 0xff != core.runq_nr {
            return Err(GpuError::Gr("reset GPU layout changed", 0));
        }
        self.core_reset_fb(core.flush_page, core.mmu_wr, core.mmu_rd);
        self.core_bind_fifo(core)
    }

    fn core_reset_fb(&self, flush: u64, mmu_wr: u64, mmu_rd: u64) {
        self.wr(0x180, 0xffff_ffff);
        self.wr(0x184, 0xffff_ffff);

        // reset pass: FIFO + every engine with a TOP reset bit, except the PMU
        let mut m = 0x100;
        for e in self.top.iter() {
            if let Some(b) = e.reset {
                m |= 1 << b;
            }
        }
        self.mc_reset(m);
        self.wr(0x88704, 0); // MSI rearm
        self.wr(0x200, 0xffff_ffff);

        // BUS
        self.wr(0x1100, 0xffff_ffff);
        self.wr(0x1140, 0x0000_000e);

        // FB init (gm200_fb_init, gp100 remapper, gm200 page)
        self.wr(0x100c10, (flush >> 8) as u32);
        self.wr(0x100cc8, (mmu_wr >> 8) as u32);
        self.wr(0x100ccc, (mmu_rd >> 8) as u32);
        self.mask(0x100cc4, 0x0006_0000, 2 << 17);
        self.mask(0x100c14, 0x0004_0000, 0);
        self.mask(0x100c80, 0x0000_1800, 0x1800);

    }

    fn core_bind_fifo(&self, core: &Core) -> Result<()> {
        self.wr(0x1704, 0x8000_0000 | (core.bar1_inst >> 12) as u32);
        wait(self.p, "bar1 bind", 2000, || self.rd(0x1710) & 0x3 == 0)?;
        core.bar1.invalidate(self)?;
        let runq_nr = core.runq_nr;

        // FIFO init (gk104_fifo_init)
        self.wr(0x204, (1u32 << runq_nr) - 1);
        self.mask(0x2a04, 0xbfff_ffff, 0xbfff_ffff);
        for q in 0..runq_nr {
            let b = q * 0x2000;
            self.mask(0x4013c + b, 0x1000_0100, 0);
            self.wr(0x40108 + b, 0xffff_ffff);
            self.wr(0x4010c + b, 0xffff_feff);
            self.wr(0x40148 + b, 0xffff_ffff);
            self.wr(0x4014c + b, 0xffff_ffff);
            self.wr(0x4012c + b, 0x000f_4240);
        }
        self.wr(0x2254, 0x1000_0000); // USERD at BAR1 VA 0
        self.wr(0x2100, 0xffff_ffff);
        self.wr(0x2140, 0xffff_ffff); // including bit 31 (non-stall), see spec §10
        self.wr(0x160, 0x100 | 0x4000_0000 | 0x1000_0000);

        Ok(())
    }

    /// Runlist and PMC_ENABLE bit of the first copy engine that does not share GR's runlist.
    pub fn async_ce(&self) -> Option<(u8, Option<u8>)> {
        self.top.iter().find(|e| matches!(e.kind, Kind::Ce(_)) && e.runlist.is_some_and(|r| r != 0)).and_then(|e| Some((e.runlist?, e.reset)))
    }

    /// PBDMA mask serving `runlist` (gk104_runq_runm).
    pub fn runlist_pbdmas(&self, core: &Core, runlist: u8) -> u32 {
        (0..core.runq_nr).filter(|&q| self.rd(0x2390 + q * 4) & (1 << runlist) != 0).fold(0, |m, q| m | 1 << q)
    }

    /// Decodes and acks pending PFIFO interrupts; returns the raw status.
    /// Services and acks PFIFO interrupts. Each MMU fault / PBDMA error is also
    /// queued for `take_faults`, whoever happened to service the interrupt.
    pub fn fifo_intr(&self) -> u32 {
        let stat = self.rd(0x2100);
        if stat == 0 {
            return 0;
        }
        let p = self.p;
        if stat & 0x1 != 0 {
            p.log(format_args!("PFIFO BIND_ERROR code {:#x}", self.rd(0x252c) & 0xff));
        }
        if stat & 0x100 != 0 {
            let code = self.rd(0x254c) & 0xff;
            p.log(format_args!("PFIFO SCHED_ERROR code {code:#x}"));
            if code == 0x0a {
                self.record(FifoFault::CtxswTimeout);
            }
        }
        if stat & 0x1000_0000 != 0 {
            let m = self.rd(0x259c);
            for u in 0..32 {
                if m & (1 << u) != 0 {
                    let b = 0x2800 + u * 16;
                    let t = self.rd(b + 12);
                    self.record(FifoFault::Mmu { inst: u64::from(self.rd(b)) << 12, unit: u });
                    p.log(format_args!(
                        "PFIFO MMU_FAULT unit {u:#x} inst {:#x} va {:#x} reason {:#x} client {:#x} hub {} access {}",
                        u64::from(self.rd(b)) << 12,
                        (u64::from(self.rd(b + 8)) << 32) | u64::from(self.rd(b + 4)),
                        t & 0x1f,
                        (t >> 8) & 0x7f,
                        (t >> 20) & 1,
                        (t >> 16) & 7
                    ));
                }
            }
            self.wr(0x259c, m);
        }
        if stat & 0x2000_0000 != 0 {
            let m = self.rd(0x25a0);
            for q in 0..32 {
                if m & (1 << q) != 0 {
                    let b = q * 0x2000;
                    let s0 = self.rd(0x40108 + b) & self.rd(0x4010c + b);
                    let addr = self.rd(0x400c0 + b);
                    self.record(FifoFault::Pbdma(self.rd(0x40120 + b) & 0xfff));
                    p.log(format_args!(
                        "PBDMA{q} intr0 {s0:#x} subc {} mthd {:#x} data {:#x} chid {}",
                        (addr >> 16) & 7,
                        addr & 0x3ffc,
                        self.rd(0x400c4 + b),
                        self.rd(0x40120 + b) & 0xfff
                    ));
                    self.wr(0x400c0 + b, 0x8060_0008);
                    self.wr(0x40108 + b, s0);
                    let s1 = self.rd(0x40148 + b) & self.rd(0x4014c + b);
                    self.wr(0x40148 + b, s1);
                }
            }
            self.wr(0x25a0, m);
        }
        if stat & 0x4000_0000 != 0 {
            self.wr(0x2a00, self.rd(0x2a00));
        }
        let other = stat & !(0x1 | 0x100 | 0x1000_0000 | 0x2000_0000 | 0x4000_0000 | 0x8000_0000);
        if other != 0 {
            p.log(format_args!("PFIFO intr {other:#x}"));
        }
        self.wr(0x2100, stat);
        stat
    }
}

/// Where a PFIFO error came from: the faulting instance block and MMU fault unit
/// (0 = GR), the channel id a PBDMA was running, or a context-switch timeout.
#[derive(Clone, Copy)]
pub enum FifoFault {
    Mmu { inst: u64, unit: u32 },
    Pbdma(u32),
    /// SCHED_ERROR CTXSW_TIMEOUT: an engine could not switch its context out
    CtxswTimeout,
}

// ---------------------------------------------------------------- channels

pub const GPFIFO_ENTRIES: u32 = 1024;

pub struct Channel {
    pub chid: u32,
    pub runlist: u8,
    pub inst: u64,
    pub vmm: Vmm,
    pub gpfifo: DmaBuf,
    pub gpfifo_va: u64,
    pub put: u32,
}

impl<'a, P: Platform + ?Sized> Gpu<'a, P> {
    /// Creates a TSG with one channel on `runlist`, bound, enabled and
    /// submitted (spec §8.5-8.7). `vmm` is the channel's address space.
    pub fn channel_new(&mut self, core: &Core, chid: u32, runlist: u8, vmm: Vmm, gpfifo_va: u64) -> Result<Channel> {
        let inst = self.valloc(0x1000, 0x1000)?;
        vmm.join(self, inst, 1 << 49);
        self.channel_with_inst(core, chid, runlist, vmm, inst, gpfifo_va)
    }

    /// As `channel_new` with a caller-prepared, VMM-joined instance block
    /// (GR channels need their context pointer written first).
    pub fn channel_with_inst(&mut self, core: &Core, chid: u32, runlist: u8, vmm: Vmm, inst: u64, gpfifo_va: u64) -> Result<Channel> {
        let ch = self.channel_setup(core, chid, runlist, vmm, inst, gpfifo_va)?;
        // runlist: TSG header (id = chid) + the channel, runq 0
        let rl = core.runlist_buf;
        self.vwr(rl, (1 << 26) | (128 << 18) | (3 << 14) | 0x2000 | chid);
        self.vwr(rl + 4, 0);
        self.vwr(rl + 8, chid);
        self.vwr(rl + 12, (inst >> 12) as u32);
        self.runlist_commit(rl, runlist, 2)?;
        Ok(ch)
    }

    /// Instance block, GPFIFO, USERD, RAMFC, bind + enable; no runlist update.
    pub fn channel_setup(&mut self, core: &Core, chid: u32, runlist: u8, vmm: Vmm, inst: u64, gpfifo_va: u64) -> Result<Channel> {

        let gpfifo = self.dma(GPFIFO_ENTRIES as usize * 8)?;
        vmm.map(self, gpfifo_va, gpfifo.iova, gpfifo.size as u64, true)?;

        Ok(self.channel_setup_prepared(core, chid, runlist, vmm, inst, gpfifo_va, gpfifo))
    }

    /// Bind and enable a channel whose GPFIFO is already mapped by its owner.
    pub fn channel_setup_prepared(&mut self, core: &Core, chid: u32, runlist: u8, vmm: Vmm, inst: u64, gpfifo_va: u64, gpfifo: DmaBuf) -> Channel {
        let userd = core.userd + u64::from(chid) * USERD_STRIDE;
        for o in [0x40, 0x44, 0x48, 0x4c, 0x50, 0x58, 0x5c, 0x60, 0x88, 0x8c] {
            self.vwr(userd + o, 0);
        }

        // RAMFC (gk104_chan_ramfc_write)
        let limit2 = GPFIFO_ENTRIES.trailing_zeros();
        let ramfc: [(u64, u32); 16] = [
            (0x08, userd as u32),
            (0x0c, (userd >> 32) as u32),
            (0x10, 0x0000_face),
            (0x30, 0xffff_f902),
            (0x48, gpfifo_va as u32),
            (0x4c, (gpfifo_va >> 32) as u32 | (limit2 << 16)),
            (0x84, 0x2040_0000),
            (0x94, 0x3000_0001),
            (0x9c, 0x0000_0100),
            (0xac, 0x0000_001f),
            (0xb8, 0xf800_0000),
            (0xe4, 0x0000_0020),
            (0xe8, chid),
            (0xf8, 0x1000_3080),
            (0xfc, 0x1000_0010),
            (0x00, 0),
        ];
        for (o, v) in ramfc {
            self.vwr(inst + o, v);
        }

        self.wr(0x800000 + chid * 8, 0x8000_0000 | (inst >> 12) as u32);
        self.mask(0x800004 + chid * 8, 0x400, 0x400);

        self.p.log(format_args!(
            "channel {chid}: runlist {runlist}, inst {inst:#x}, pdb {:#x}, gpfifo va {gpfifo_va:#x} iova {:#x}, ccsr {:#x}",
            vmm.pdb,
            gpfifo.iova,
            self.rd(0x800004 + chid * 8)
        ));
        Channel { chid, runlist, inst, vmm, gpfifo, gpfifo_va, put: 0 }
    }

    pub fn runlist_commit(&self, rl_pa: u64, runlist: u8, count: u32) -> Result<()> {
        self.runlist_submit(rl_pa, runlist, count);
        let r = self.runlist_wait(runlist);
        self.fifo_intr();
        r
    }

    pub fn runlist_submit(&self, rl_pa: u64, runlist: u8, count: u32) {
        self.wr(0x2270, (rl_pa >> 12) as u32);
        self.wr(0x2274, (u32::from(runlist) << 20) | count);
    }

    /// Channel (TSG) id an engine is on or switching from/to, from its status
    /// register (gk104_engn_status + gf100_gr_chsw_load for GR).
    pub fn engine_chid(&self, engine: u32) -> Option<u32> {
        let st = self.rd(0x2640 + engine * 8);
        let (busy, chsw, save, load) = (st & 0x8000_0000 != 0, st & 0x8000 != 0, st & 0x4000 != 0, st & 0x2000 != 0);
        let (prev, next) = (st & 0xfff, (st >> 16) & 0xfff);
        if busy && chsw {
            if load && save {
                Some(if self.rd(0x409808) & 0x0008_0000 != 0 { next } else { prev })
            } else if load {
                Some(next)
            } else {
                Some(prev)
            }
        } else if load {
            Some(prev)
        } else if busy {
            Some(prev)
        } else {
            None
        }
    }

    pub fn runlist_wait(&self, runlist: u8) -> Result<()> {
        wait(self.p, "runlist update", 2000, || self.rd(0x2284 + u32::from(runlist) * 8) & 0x0010_0000 == 0)
    }

    /// Appends one GPFIFO entry for `ndw` dwords at `pb_va` and kicks the channel
    /// by writing GP_PUT into its USERD through BAR1.
    pub fn submit(&self, ch: &mut Channel, pb_va: u64, ndw: u32) -> Result<()> {
        let i = (ch.put % GPFIFO_ENTRIES) as usize;
        ch.gpfifo.wr32(i * 8, pb_va as u32);
        ch.gpfifo.wr32(i * 8 + 4, ((pb_va >> 32) as u32 & 0xff) | (ndw << 10));
        ch.put = (ch.put + 1) % GPFIFO_ENTRIES;
        core::sync::atomic::fence(core::sync::atomic::Ordering::SeqCst);
        let (bar1, _) = self.p.bar1().ok_or(GpuError::NoBar1)?;
        let gp_put = u64::from(ch.chid) * USERD_STRIDE + 0x8c;
        unsafe { core::ptr::write_volatile(bar1.add(gp_put as usize) as *mut u32, ch.put) };
        Ok(())
    }

    pub fn gp_get(&self, ch: &Channel) -> u32 {
        let (bar1, _) = self.p.bar1().unwrap_or((core::ptr::null_mut(), 0));
        if bar1.is_null() {
            return u32::MAX;
        }
        let o = u64::from(ch.chid) * USERD_STRIDE + 0x88;
        unsafe { core::ptr::read_volatile(bar1.add(o as usize) as *const u32) }
    }
}

// ---------------------------------------------------------------- CE test

#[derive(Clone, Copy, Debug, Default)]
pub struct CeTest {
    pub bytes: u32,
    pub mismatches: u32,
    pub semaphore_ok: bool,
    pub nonstall_seen: bool,
    pub elapsed_us: u32,
}

impl<'a, P: Platform + ?Sized> Gpu<'a, P> {
    /// Copies a VRAM pattern to system memory with PASCAL_DMA_COPY_B on the
    /// first async copy engine, then releases a host semaphore and raises a
    /// non-stall interrupt (spec §9.4).
    pub fn ce_test(&mut self, core: &Core, len: u32) -> Result<CeTest> {
        let ce = self
            .top
            .iter()
            .filter(|e| matches!(e.kind, Kind::Ce(_)) && e.runlist.is_some_and(|r| r != 0))
            .copied()
            .next()
            .ok_or(GpuError::NoEngine("async CE"))?;
        let runlist = ce.runlist.unwrap();
        self.p.log(format_args!("CE test on {:?} (runlist {runlist}, PBDMAs {:#x})", ce.kind, self.runlist_pbdmas(core, runlist)));

        let vmm = Vmm::new(self, false)?;
        const PB_VA: u64 = 0x20_0000;
        const GPFIFO_VA: u64 = 0x21_0000;
        const SRC_VA: u64 = 0x40_0000;
        const DST_VA: u64 = 0x80_0000;
        const SEM_VA: u64 = 0x30_0000;

        let len64 = u64::from(len).next_multiple_of(0x1000);
        let src = self.valloc(len64, 0x1000)?;
        for i in 0..len / 4 {
            self.vwr(src + u64::from(i) * 4, 0xc0de_0000 ^ (i.wrapping_mul(0x9e37_79b9)));
        }
        let dst = self.dma(len64 as usize)?;
        dst.fill(0xee);
        let sem = self.dma(0x1000)?;
        let pb = self.dma(0x1000)?;
        vmm.map(self, SRC_VA, src, len64, false)?;
        vmm.map(self, DST_VA, dst.iova, len64, true)?;
        vmm.map(self, SEM_VA, sem.iova, 0x1000, true)?;
        vmm.map(self, PB_VA, pb.iova, 0x1000, true)?;

        let mut ch = self.channel_new(core, 0, runlist, vmm, GPFIFO_VA)?;
        if self.fifo_intr() & !0x4000_0000 != 0 {
            return Err(GpuError::Fifo(0));
        }

        const PAYLOAD: u32 = 0x1234_5678;
        let mut words = [0u32; 64];
        let mut push = Push::new(&mut words);
        push.mthd(4, 0x0000, &[0xc1b5])
            .mthd(4, 0x400, &[(SRC_VA >> 32) as u32, SRC_VA as u32, (DST_VA >> 32) as u32, DST_VA as u32, len, len, len, 1])
            .imm(4, 0x300, 0x186)
            .mthd(0, 0x10, &[(SEM_VA >> 32) as u32, SEM_VA as u32, PAYLOAD, 0x2])
            .mthd(0, 0x20, &[0]);
        let ndw = push.len() as u32;
        for (i, w) in push.words().iter().enumerate() {
            pb.wr32(i * 4, *w);
        }

        self.wr(0x2100, 0x8000_0000);
        let t0 = self.rd(regs::PTIMER_TIME_0);
        self.submit(&mut ch, PB_VA, ndw)?;
        let done = wait(self.p, "semaphore", 2000, || sem.rd32(0) == PAYLOAD);
        let t1 = self.rd(regs::PTIMER_TIME_0);
        let nonstall = self.rd(0x2100) & 0x8000_0000 != 0;
        let pmc = self.rd(0x100);
        let stat = self.fifo_intr();

        let mut mismatches = 0;
        for i in 0..len / 4 {
            if dst.rd32(i as usize * 4) != 0xc0de_0000 ^ (i.wrapping_mul(0x9e37_79b9)) {
                mismatches += 1;
            }
        }
        self.p.log(format_args!(
            "CE test: semaphore {} ({:#x}), GP_GET {}, {} / {} words wrong, PFIFO intr {stat:#x}, PMC_INTR {pmc:#x}, engine status {:#x}",
            if done.is_ok() { "released" } else { "NOT released" },
            sem.rd32(0),
            self.gp_get(&ch),
            mismatches,
            len / 4,
            self.rd(0x2640 + u32::from(ce.engine.unwrap_or(0)) * 8)
        ));
        if done.is_err() {
            self.dump_hang(core, &ch);
        }
        Ok(CeTest {
            bytes: len,
            mismatches,
            semaphore_ok: done.is_ok(),
            nonstall_seen: nonstall,
            elapsed_us: t1.wrapping_sub(t0) / 1000,
        })
    }

    pub fn dump_hang(&self, core: &Core, ch: &Channel) {
        let p = self.p;
        p.log(format_args!(
            "hang: ccsr {:#x} chan-bind {:#x} 0x2630 {:#x} 0x2254 {:#x} 0x1704 {:#x} 0x1710 {:#x}",
            self.rd(0x800004 + ch.chid * 8),
            self.rd(0x800000 + ch.chid * 8),
            self.rd(0x2630),
            self.rd(0x2254),
            self.rd(0x1704),
            self.rd(0x1710)
        ));
        for q in 0..core.runq_nr {
            let b = q * 0x2000;
            p.log(format_args!(
                "PBDMA{q}: gp_base {:#x}/{:#x} gp_get {:#x} gp_put {:#x} get {:#x} chid {:#x} intr0 {:#x} status? {:#x}",
                self.rd(0x40048 + b),
                self.rd(0x4004c + b),
                self.rd(0x40014 + b),
                self.rd(0x40000 + b),
                self.rd(0x40018 + b),
                self.rd(0x40120 + b),
                self.rd(0x40108 + b),
                self.rd(0x40118 + b)
            ));
        }
        for e in self.top.iter() {
            if let Some(id) = e.engine {
                p.log(format_args!("engine {:?} status {:#x}", e.kind, self.rd(0x2640 + u32::from(id) * 8)));
            }
        }
        p.log(format_args!(
            "PMC_INTR {:#x} PFIFO {:#x} privring {:#x}/{:#x} bus {:#x}",
            self.rd(0x100),
            self.rd(0x2100),
            self.rd(0x120058),
            self.rd(0x12005c),
            self.rd(0x1100)
        ));
    }
}
