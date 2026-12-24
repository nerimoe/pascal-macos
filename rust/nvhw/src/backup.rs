//! CPU-owned sleep storage, never submitted to the GPU.

use crate::alloc::StaticCell;
use crate::gpu::{Core, Gpu, GpuError, Mover, Moving, Result, Window};
use crate::platform::{DmaBuf, Platform};

const CHUNK: usize = 0x10000;
// 2 GiB GP108 plus one partial chunk for each possible allocator range.
const MAX_CHUNKS: usize = (2 << 30) / CHUNK + 4096;

struct Chunk {
    addr: u64,
    len: usize,
    buf: DmaBuf,
    checksum: u64,
}

static STORAGE: StaticCell<[Option<Chunk>; MAX_CHUNKS]> = StaticCell::new([const { None }; MAX_CHUNKS]);

/// How backup bytes reach VRAM: the copy engine, or CPU accesses when that fails.
pub(crate) enum Path<'g, 'a, P: Platform + ?Sized> {
    Engine(Moving),
    Cpu(Window<'g, 'a, P>),
}

impl<P: Platform + ?Sized> Path<'_, '_, P> {
    fn read(&mut self, g: &Gpu<'_, P>, addr: u64, out: &mut [u8]) -> Result<()> {
        match self { Path::Engine(m) => m.read(g, addr, out), Path::Cpu(w) => w.read(addr, out) }
    }
    fn write(&mut self, g: &Gpu<'_, P>, addr: u64, data: &[u8]) -> Result<()> {
        match self { Path::Engine(m) => m.write(g, addr, data), Path::Cpu(w) => w.write(addr, data) }
    }
}

pub(crate) struct VramBackup {
    chunks: &'static mut [Option<Chunk>],
    count: usize,
    sealed: bool,
}

impl Chunk {
    fn holds(&self, addr: u64) -> bool { (self.addr..self.addr + self.len as u64).contains(&addr) }
}

// Accidental-corruption detection, not an authentication boundary.
fn checksum(addr: u64, bytes: &[u8]) -> u64 {
    let mut hash = 0xcbf2_9ce4_8422_2325u64;
    // One 64-bit word per step: lengths are whole pages (see save and validate).
    for w in [addr, bytes.len() as u64].into_iter().chain(bytes.chunks_exact(8).map(|c| u64::from_le_bytes(c.try_into().unwrap()))) {
        hash = (hash ^ w).wrapping_mul(0x100_0000_01b3);
        hash ^= hash >> 32;
    }
    hash
}

impl VramBackup {
    /// Same single-device lifetime as the global VRAM/channel tables.
    pub fn new() -> Self {
        let chunks = unsafe { STORAGE.get_mut() };
        assert!(chunks.iter().all(Option::is_none));
        Self { chunks, count: 0, sealed: false }
    }

    fn allocate<P: Platform + ?Sized>(&mut self, p: &P, addr: u64, len: usize) -> Result<()> {
        if self.count == self.chunks.len() { return Err(GpuError::OutOfSysmem); }
        let buf = p.backup_alloc(len).ok_or(GpuError::OutOfSysmem)?;
        self.chunks[self.count] = Some(Chunk { addr, len, buf, checksum: 0 });
        self.count += 1;
        if buf.cpu.is_null() || buf.size < len { return Err(GpuError::Gr("VRAM backup allocation", 0)); }
        Ok(())
    }

    pub fn save<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, path: &mut Path<'_, '_, P>, addr: u64, len: u64) -> Result<()> {
        if self.sealed || len == 0 || addr & 0xfff != 0 || len & 0xfff != 0 {
            return Err(GpuError::Gr("VRAM backup range", addr as u32));
        }
        let mut offset = 0;
        while offset < len {
            let n = (len - offset).min(CHUNK as u64) as usize;
            self.allocate(g.p, addr + offset, n)?;
            let c = self.chunks[self.count - 1].as_mut().unwrap();
            let bytes = unsafe { core::slice::from_raw_parts_mut(c.buf.cpu, n) };
            path.read(g, c.addr, bytes)?;
            // Must agree with plain register reads (a few words per chunk: each takes microseconds).
            for i in (0..n).step_by(0x4000) {
                if g.vrd(c.addr + i as u64) != u32::from_le_bytes(bytes[i..i + 4].try_into().unwrap()) {
                    return Err(GpuError::Gr("VRAM backup burst read", (c.addr + i as u64) as u32));
                }
            }
            c.checksum = checksum(c.addr, bytes);
            offset += n as u64;
        }
        Ok(())
    }

    pub fn seal(&mut self) -> Result<()> {
        if self.count == 0 { return Err(GpuError::Gr("empty VRAM backup", 0)); }
        self.sealed = true;
        Ok(())
    }

    pub(crate) fn validate(&self, size: u64, wpr: (u64, u64)) -> Result<()> {
        if !self.sealed || self.count == 0 { return Err(GpuError::Gr("VRAM backup not sealed", 0)); }
        let mut previous_end = 0x40000;
        for slot in &self.chunks[..self.count] {
            let c = slot.as_ref().ok_or(GpuError::Gr("VRAM backup missing chunk", 0))?;
            let end = c.addr.checked_add(c.len as u64).ok_or(GpuError::Gr("VRAM backup address", 0))?;
            if c.addr < previous_end || c.addr & 0xfff != 0 || c.len == 0 || c.len > CHUNK
                || c.len & 0xfff != 0 || c.len > c.buf.size || c.buf.cpu.is_null()
                || end > size.saturating_sub(0x100000) || (c.addr < wpr.1 && end > wpr.0) {
                return Err(GpuError::Gr("VRAM backup bounds", c.addr as u32));
            }
            let bytes = unsafe { core::slice::from_raw_parts(c.buf.cpu, c.len) };
            if checksum(c.addr, bytes) != c.checksum { return Err(GpuError::Gr("VRAM backup checksum", c.addr as u32)); }
            previous_end = end;
        }
        Ok(())
    }

    pub fn poison<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>, wpr: (u64, u64)) -> Result<()> {
        self.validate(g.vram_size, wpr)?;
        for c in self.chunks[..self.count].iter().flatten() {
            let bytes = unsafe { core::slice::from_raw_parts(c.buf.cpu, c.len) };
            for (i, word) in bytes.chunks_exact(4).enumerate() {
                g.vwr(c.addr + i as u64 * 4, !u32::from_le_bytes(word.try_into().unwrap()));
            }
        }
        g.flush_vram()?;
        let mut pages = 0;
        for c in self.chunks[..self.count].iter().flatten() {
            let bytes = unsafe { core::slice::from_raw_parts(c.buf.cpu, c.len) };
            for i in (0..c.len).step_by(0x1000) {
                if g.vrd(c.addr + i as u64) != !u32::from_le_bytes(bytes[i..i + 4].try_into().unwrap()) {
                    return Err(GpuError::Gr("VRAM loss injection", (c.addr + i as u64) as u32));
                }
                pages += 1;
            }
        }
        g.p.log(format_args!("VRAM loss injection: every saved word complemented; {pages} page samples verified"));
        Ok(())
    }

    pub fn restore<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, core: &Core, mover: &Mover, wpr: (u64, u64)) -> Result<()> {
        // Validate every chunk before the first GPU write, including later chunks.
        self.validate(g.vram_size, wpr)?;
        g.invalidate_pramin(); // the window register did not survive a power loss
        // BAR1 translation first: its tables through PRAMIN, then MMU and BAR1 setup.
        for page in core.win_pages {
            let c = self.chunks[..self.count].iter().flatten().find(|c| c.addr <= page && page + 0x1000 <= c.addr + c.len as u64)
                .ok_or(GpuError::Gr("VRAM backup lacks BAR1 tables", page as u32))?;
            let bytes = unsafe { core::slice::from_raw_parts(c.buf.cpu, c.len) };
            let o = (page - c.addr) as usize;
            g.vwrite(page, &bytes[o..o + 0x1000]);
        }
        g.flush_vram()?;
        g.core_restore(core)?;
        let by_engine = match mover.start(g, core) {
            Ok(m) => {
                let mut path = Path::Engine(m);
                let copied = self.write_back(g, &mut path, Some(core.userd));
                let Path::Engine(m) = path else { unreachable!() };
                copied.and(m.stop(g))
            }
            Err(e) => Err(e),
        };
        if let Err(e) = by_engine {
            g.p.log(format_args!("VRAM restore: copy engine failed ({e:?}), using the CPU"));
            g.core_restore(core)?; // also resets the copy engine
            self.write_back(g, &mut Path::Cpu(Window::new(g, core)), None)?;
        } else {
            // The engine's own USERD lives here, so this chunk waits until its channel is gone.
            let c = self.chunks[..self.count].iter().flatten().find(|c| c.holds(core.userd))
                .ok_or(GpuError::Gr("VRAM backup lacks USERD", 0))?;
            let bytes = unsafe { core::slice::from_raw_parts(c.buf.cpu, c.len) };
            g.vwrite(c.addr, bytes);
            g.flush_vram()?;
            for (i, w) in bytes.chunks_exact(4).enumerate() {
                if g.vrd(c.addr + i as u64 * 4).to_le_bytes() != *w { return Err(GpuError::Gr("VRAM restore readback", c.addr as u32)); }
            }
        }
        g.p.log(format_args!("VRAM restore: all {} bytes verified before MMU/PMU/channel restart, copy engine {}", self.bytes(), by_engine.is_ok()));
        Ok(())
    }

    /// Writes every chunk except the one holding `skip`, then reads all of them back.
    fn write_back<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>, path: &mut Path<'_, '_, P>, skip: Option<u64>) -> Result<()> {
        let chunks = || self.chunks[..self.count].iter().flatten().filter(|c| skip.is_none_or(|a| !c.holds(a)));
        for c in chunks() {
            path.write(g, c.addr, unsafe { core::slice::from_raw_parts(c.buf.cpu, c.len) })?;
        }
        g.flush_vram()?;
        let check = g.p.backup_alloc(CHUNK).ok_or(GpuError::OutOfSysmem)?;
        let mut result = Ok(());
        for c in chunks() {
            let (expected, read) = unsafe { (core::slice::from_raw_parts(c.buf.cpu, c.len), core::slice::from_raw_parts_mut(check.cpu, c.len)) };
            result = path.read(g, c.addr, read);
            if result.is_ok() && *read != *expected { result = Err(GpuError::Gr("VRAM restore readback", c.addr as u32)); }
            if result.is_err() { break; }
        }
        if !unsafe { g.p.backup_free(check) } { return Err(GpuError::Gr("VRAM restore scratch free", 0)); }
        result
    }

    pub fn bytes(&self) -> usize { self.chunks[..self.count].iter().flatten().map(|c| c.len).sum() }

    pub fn clear<P: Platform + ?Sized>(&mut self, p: &P) -> Result<()> {
        self.sealed = false;
        for (i, slot) in self.chunks[..self.count].iter_mut().enumerate() {
            let Some(c) = slot else { continue; };
            // No GPU VA or submitted command has ever referenced the backup.
            if !unsafe { p.backup_free(c.buf) } { return Err(GpuError::Gr("VRAM backup free quarantined", i as u32)); }
            *slot = None;
        }
        self.count = 0;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::io::{Env, Mmio, PciConfig};
    use crate::vbios::MmioWrite;
    use core::cell::Cell;

    struct Memory { remaining: Cell<usize>, live: Cell<usize>, fail_free: Cell<bool> }
    impl Mmio for Memory { fn rd32(&self, _: u32) -> u32 { panic!("unexpected MMIO") } fn len(&self) -> u64 { 0 } }
    impl MmioWrite for Memory { fn wr32(&self, _: u32, _: u32) { panic!("unexpected MMIO") } }
    impl Env for Memory { fn sleep_ms(&self, _: u32) {} fn log(&self, _: core::fmt::Arguments<'_>) {} }
    impl PciConfig for Memory { fn read32(&self, _: u16) -> u32 { panic!("unexpected PCI") } }
    impl Platform for Memory {
        fn cfg_wr32(&self, _: u16, _: u32) { panic!("unexpected PCI") }
        fn dma_alloc(&self, size: usize) -> Option<DmaBuf> {
            if self.remaining.get() == 0 { return None; }
            self.remaining.set(self.remaining.get() - 1);
            self.live.set(self.live.get() + 1);
            let bytes = std::boxed::Box::leak(std::vec![0; size].into_boxed_slice());
            Some(DmaBuf { cpu: bytes.as_mut_ptr(), iova: 0x100000000, size })
        }
        unsafe fn dma_free(&self, b: DmaBuf) -> bool {
            if self.fail_free.get() { return false; }
            drop(unsafe { std::boxed::Box::from_raw(core::ptr::slice_from_raw_parts_mut(b.cpu, b.size)) });
            self.live.set(self.live.get() - 1);
            true
        }
    }

    #[test]
    fn partial_allocation_and_corruption_fail_closed() {
        let p = Memory { remaining: Cell::new(2), live: Cell::new(0), fail_free: Cell::new(false) };
        let slots = std::boxed::Box::leak(std::vec![None, None, None].into_boxed_slice());
        let mut b = VramBackup { chunks: slots, count: 0, sealed: false };
        assert!(b.seal().is_err());
        b.allocate(&p, 0x40000, 0x1000).unwrap();
        b.allocate(&p, 0x41000, 0x1000).unwrap();
        assert_eq!(b.allocate(&p, 0x42000, 0x1000), Err(GpuError::OutOfSysmem));
        assert_eq!(p.live.get(), 2);
        for c in b.chunks[..b.count].iter_mut().flatten() {
            c.checksum = checksum(c.addr, unsafe { core::slice::from_raw_parts(c.buf.cpu, c.len) });
        }
        b.seal().unwrap();
        let wpr = (0x200000, 0x300000);
        assert_eq!(b.validate(8 << 20, wpr), Ok(()));
        unsafe { *b.chunks[1].as_mut().unwrap().buf.cpu ^= 1; }
        assert!(b.validate(8 << 20, wpr).is_err());
        unsafe { *b.chunks[1].as_mut().unwrap().buf.cpu ^= 1; }
        b.chunks[1].as_mut().unwrap().addr = 0x40000;
        assert!(b.validate(8 << 20, wpr).is_err());
        b.chunks[1].as_mut().unwrap().addr = 0x41000;
        assert!(b.validate(8 << 20, (0x41000, 0x42000)).is_err());
        p.fail_free.set(true);
        assert!(b.clear(&p).is_err());
        assert_eq!(p.live.get(), 2);
        assert!(b.validate(8 << 20, wpr).is_err());
        p.fail_free.set(false);
        b.clear(&p).unwrap();
        assert_eq!(p.live.get(), 0);
        assert_eq!(b.count, 0);
    }
}
