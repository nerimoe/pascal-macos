//! Platform abstraction the GPU bring-up code runs on. Implemented by the
//! macOS kext shell (over IOKit) and by the Linux VFIO harness.

use crate::io::{Env, Mmio, PciConfig, Sink};
use crate::vbios::MmioWrite;

/// A physically contiguous, GPU-visible system-memory buffer.
#[derive(Clone, Copy, Debug)]
pub struct DmaBuf {
    pub cpu: *mut u8,
    /// Address the GPU uses (IOVA behind an IOMMU, else physical).
    pub iova: u64,
    pub size: usize,
}

impl DmaBuf {
    pub fn rd32(&self, off: usize) -> u32 {
        assert!(off + 4 <= self.size);
        unsafe { core::ptr::read_volatile(self.cpu.add(off) as *const u32) }
    }
    pub fn wr32(&self, off: usize, v: u32) {
        assert!(off + 4 <= self.size);
        unsafe { core::ptr::write_volatile(self.cpu.add(off) as *mut u32, v) }
    }
    pub fn fill(&self, v: u8) {
        unsafe { core::ptr::write_bytes(self.cpu, v, self.size) }
    }
}

pub trait Platform: Mmio + MmioWrite + Env + PciConfig {
    fn cfg_wr32(&self, off: u16, v: u32);
    /// Zeroed, 4 KiB-aligned, GPU-visible memory; `None` when out of memory.
    fn dma_alloc(&self, size: usize) -> Option<DmaBuf>;
    /// Release only after all GPU mappings and in-flight references are gone.
    /// False keeps the backing allocation quarantined until a cold restart.
    /// # Safety
    /// `buf` is a live allocation from this platform, with no remaining references.
    unsafe fn dma_free(&self, buf: DmaBuf) -> bool;
    /// Page-aligned CPU-only memory for sleep backups. DMA memory by default; a platform with a cheaper
    /// allocator overrides both (no physical contiguity needed, so it stays fast under memory pressure).
    fn backup_alloc(&self, size: usize) -> Option<DmaBuf> { self.dma_alloc(size) }
    /// # Safety
    /// `buf` is a live allocation from `backup_alloc`, with no remaining references.
    unsafe fn backup_free(&self, buf: DmaBuf) -> bool { unsafe { self.dma_free(buf) } }
    /// A mapping of BAR1 (VRAM aperture) for CPU access, if available.
    fn bar1(&self) -> Option<(*mut u8, u64)> {
        None
    }
    /// Burst copy between `cpu` and the BAR1 range at `gpu::WIN_VA` + `off` (all 64-byte aligned).
    /// Ordered against register accesses before and after it. False: not supported, nothing copied
    /// (`len` 0 asks whether it is supported).
    /// # Safety
    /// `cpu` is valid for `len` bytes and `off + len` stays inside the window.
    unsafe fn window_copy(&self, _off: u32, _cpu: *mut u8, _len: usize, _write: bool) -> bool {
        false
    }
}

/// Lets `&mut dyn Sink` style publishing coexist with a shared platform.
pub struct NullSink;
impl Sink for NullSink {
    fn num(&mut self, _: &str, _: u64, _: u8) {}
    fn text(&mut self, _: &str, _: &str) {}
    fn flag(&mut self, _: &str, _: bool) {}
}
