//! VRAM access through the BAR0 PRAMIN window, and a VRAM read/write test.
//!
//! nouveau `subdev/instmem/nv50.c`: 0x001700 selects a 1 MiB-aligned VRAM
//! window (base >> 16), visible at BAR0 0x700000..0x7fffff. This works as soon
//! as devinit has trained the memory controller; it needs no page tables.

use crate::io::{Env, Sink, StackStr};
use crate::vbios::MmioWrite;
use core::fmt::Write;

pub const BAR0_WINDOW: u32 = 0x001700;
pub const PRAMIN: u32 = 0x700000;
const WINDOW_MASK: u64 = 0xf_ffff;

/// GP102 FB: write 2, then bit 4 = video-protected region locked
/// (gp102_fb_vpr_scrub_required).
pub const FB_VPR_STATUS: u32 = 0x100cd0;

pub struct Pramin<'a, M: MmioWrite + ?Sized> {
    bar0: &'a M,
    saved: u32,
    cur: Option<u64>,
}

impl<'a, M: MmioWrite + ?Sized> Pramin<'a, M> {
    pub fn new(bar0: &'a M) -> Self {
        Self { bar0, saved: bar0.rd32(BAR0_WINDOW), cur: None }
    }

    fn select(&mut self, addr: u64) -> u32 {
        let base = addr & !WINDOW_MASK;
        if self.cur != Some(base) {
            self.bar0.wr32(BAR0_WINDOW, (base >> 16) as u32);
            self.cur = Some(base);
        }
        PRAMIN + (addr & WINDOW_MASK) as u32
    }

    pub fn rd32(&mut self, addr: u64) -> u32 {
        let o = self.select(addr);
        self.bar0.rd32(o)
    }

    pub fn wr32(&mut self, addr: u64, v: u32) {
        let o = self.select(addr);
        self.bar0.wr32(o, v)
    }
}

impl<M: MmioWrite + ?Sized> Drop for Pramin<'_, M> {
    fn drop(&mut self) {
        self.bar0.wr32(BAR0_WINDOW, self.saved);
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct VramTest {
    pub blocks: u32,
    pub words: u32,
    pub mismatches: u32,
    pub first_bad: Option<(u64, u32, u32)>,
    pub restored: bool,
}

const WORDS: usize = 64;
const MAX_BLOCKS: usize = 8;

/// Test addresses spread over VRAM, avoiding the 256 KiB head and 1 MiB tail
/// nouveau keeps reserved (gp102_ram_new).
pub fn test_addresses(vram: u64, out: &mut [u64; MAX_BLOCKS]) -> usize {
    let cands = [1 << 20, 64 << 20, 512 << 20, 1 << 30, 3 << 29, vram.saturating_sub(2 << 20)];
    let mut n = 0;
    for a in cands {
        if a >= (1 << 20) && a + (WORDS as u64) * 4 <= vram.saturating_sub(1 << 20) && n < MAX_BLOCKS {
            out[n] = a;
            n += 1;
        }
    }
    n
}

fn pattern(addr: u64, i: usize) -> u32 {
    // distinct per address and word, so aliasing between blocks shows up
    let a = addr + 4 * i as u64;
    (a as u32) ^ ((a >> 32) as u32) ^ 0xa5c3_0f96
}

/// Writes address-derived patterns into every block, verifies them all
/// (catches aliasing), repeats with the complement, then restores the
/// original contents.
pub fn vram_test<M, E, S>(bar0: &M, env: &E, sink: &mut S, vram: u64) -> VramTest
where
    M: MmioWrite + ?Sized,
    E: Env + ?Sized,
    S: Sink + ?Sized,
{
    let mut addrs = [0u64; MAX_BLOCKS];
    let n = test_addresses(vram, &mut addrs);
    let mut saved = [[0u32; WORDS]; MAX_BLOCKS];
    let mut r = VramTest { blocks: n as u32, ..Default::default() };
    let window_before = bar0.rd32(BAR0_WINDOW);
    {
        let mut pm = Pramin::new(bar0);
        for b in 0..n {
            for i in 0..WORDS {
                saved[b][i] = pm.rd32(addrs[b] + 4 * i as u64);
            }
        }
        for invert in [false, true] {
            let x = if invert { 0xffff_ffff } else { 0 };
            for b in 0..n {
                for i in 0..WORDS {
                    pm.wr32(addrs[b] + 4 * i as u64, pattern(addrs[b], i) ^ x);
                }
            }
            for b in 0..n {
                for i in 0..WORDS {
                    let a = addrs[b] + 4 * i as u64;
                    let want = pattern(addrs[b], i) ^ x;
                    let got = pm.rd32(a);
                    r.words += 1;
                    if got != want {
                        r.mismatches += 1;
                        r.first_bad.get_or_insert((a, want, got));
                    }
                }
            }
        }
        let mut restored = true;
        for b in 0..n {
            for i in 0..WORDS {
                let a = addrs[b] + 4 * i as u64;
                pm.wr32(a, saved[b][i]);
                restored &= pm.rd32(a) == saved[b][i];
            }
        }
        r.restored = restored;
    }

    let mut key = StackStr::<48>::new();
    for (b, a) in addrs[..n].iter().enumerate() {
        key.clear();
        let _ = write!(key, "VRAMTest/Addresses/{b}");
        sink.num(key.as_str(), *a, 64);
    }
    sink.num("VRAMTest/Blocks", r.blocks.into(), 32);
    sink.num("VRAMTest/Words", r.words.into(), 32);
    sink.num("VRAMTest/Mismatches", r.mismatches.into(), 32);
    sink.flag("VRAMTest/Restored", r.restored);
    sink.flag("VRAMTest/WindowRestored", bar0.rd32(BAR0_WINDOW) == window_before);
    if let Some((a, w, g)) = r.first_bad {
        sink.num("VRAMTest/FirstBadAddr", a, 64);
        sink.num("VRAMTest/FirstBadExpected", w.into(), 32);
        sink.num("VRAMTest/FirstBadGot", g.into(), 32);
    }
    env.log(format_args!(
        "VRAM test: {} blocks, {} words checked, {} mismatches{}, originals restored: {}",
        r.blocks,
        r.words,
        r.mismatches,
        match r.first_bad {
            Some(_) => " (see VRAMTest/FirstBad*)",
            None => "",
        },
        r.restored
    ));
    r
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::falcon::tests::NoEnv;
    use crate::io::Mmio;
    use core::cell::RefCell;
    use std::collections::BTreeMap;

    /// BAR0 with a PRAMIN window onto a sparse VRAM model; `alias_mask`
    /// drops high address bits to model a memory that wraps.
    struct FakeVram {
        window: RefCell<u32>,
        vram: RefCell<BTreeMap<u64, u32>>,
        alias_mask: u64,
    }
    impl Mmio for FakeVram {
        fn rd32(&self, off: u32) -> u32 {
            match off {
                BAR0_WINDOW => *self.window.borrow(),
                o if o >= PRAMIN && o < PRAMIN + 0x100000 => {
                    let a = ((u64::from(*self.window.borrow()) << 16) + u64::from(o - PRAMIN)) & self.alias_mask;
                    *self.vram.borrow().get(&a).unwrap_or(&0x1234_5678)
                }
                _ => 0,
            }
        }
        fn len(&self) -> u64 {
            16 << 20
        }
    }
    impl MmioWrite for FakeVram {
        fn wr32(&self, off: u32, v: u32) {
            match off {
                BAR0_WINDOW => *self.window.borrow_mut() = v,
                o if o >= PRAMIN && o < PRAMIN + 0x100000 => {
                    let a = ((u64::from(*self.window.borrow()) << 16) + u64::from(o - PRAMIN)) & self.alias_mask;
                    self.vram.borrow_mut().insert(a, v);
                }
                _ => {}
            }
        }
    }
    struct Null;
    impl Sink for Null {
        fn num(&mut self, _: &str, _: u64, _: u8) {}
        fn text(&mut self, _: &str, _: &str) {}
        fn flag(&mut self, _: &str, _: bool) {}
    }

    #[test]
    fn good_vram_passes_and_is_restored() {
        let v = FakeVram { window: RefCell::new(0x77), vram: Default::default(), alias_mask: u64::MAX };
        let r = vram_test(&v, &NoEnv, &mut Null, 2 << 30);
        assert_eq!((r.blocks, r.mismatches, r.restored), (6, 0, true));
        assert_eq!(*v.window.borrow(), 0x77);
        assert!(v.vram.borrow().values().all(|&x| x == 0x1234_5678));
    }

    #[test]
    fn aliasing_vram_is_caught() {
        // only 512 MiB really present: 1 GiB aliases 0, etc.
        let v = FakeVram { window: RefCell::new(0), vram: Default::default(), alias_mask: (512 << 20) - 1 };
        let r = vram_test(&v, &NoEnv, &mut Null, 2 << 30);
        assert!(r.mismatches > 0);
    }
}
