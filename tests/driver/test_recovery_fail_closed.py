"""Compile actual Rust recovery/latch methods with injected engine failures.

Usage: python3 tests/driver/test_recovery_fail_closed.py REPO OUTPUT
CPU control-flow model only: no driver, firmware or GPU is loaded.
"""
from pathlib import Path
import os
import subprocess
import sys

root, output = map(Path, sys.argv[1:])
output.mkdir(parents=True, exist_ok=True)
source = (root / "rust/nvhw/src/device.rs").read_text()


def method(name):
    start = source.index("fn " + name + "(")
    brace = source.index("{", start)
    depth = 1
    end = brace + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


harness = r'''
use std::cell::{Cell, RefCell};
#[derive(Clone, Copy, Debug)]
struct GpuError;
type Result<T> = std::result::Result<T, GpuError>;
struct Platform { logs: RefCell<Vec<String>> }
impl Platform {
    fn log(&self, a: std::fmt::Arguments<'_>) { self.logs.borrow_mut().push(a.to_string()); }
    fn sleep_ms(&self, _: u32) {}
}
struct Gpu<'a> {
    p: &'a Platform,
    blocked: Cell<u32>,
    writes: RefCell<Vec<(u32, u32)>>,
    stuck_preempt: bool,
    stuck_runlist: bool,
    last_runlist: u8,
    fault: Cell<Option<FifoFault>>,
    interrupts: Cell<u32>,
    engine_resets: Cell<u32>,
}
impl Gpu<'_> {
    fn rd(&self, r: u32) -> u32 {
        if r == 0x2634 && self.stuck_preempt { 0x0010_0000 } else { 0 }
    }
    fn wr(&self, r: u32, v: u32) { self.writes.borrow_mut().push((r, v)); }
    fn mask(&self, r: u32, m: u32, v: u32) {
        if r == 0x2630 { self.blocked.set((self.blocked.get() & !m) | v); }
        self.wr(r, v);
    }
    fn mc_reset(&self, bits: u32) { self.engine_resets.set(self.engine_resets.get() | bits); }
    fn runlist_wait(&self, rl: u8) -> Result<()> {
        // With a copy engine its runlist is the one that sticks: both must be waited for.
        if self.stuck_runlist && rl == self.last_runlist { Err(GpuError) } else { Ok(()) }
    }
    fn fifo_intr(&self) -> u32 { self.interrupts.set(self.interrupts.get() + 1); 1 }
    fn take_faults(&self) -> [Option<FifoFault>; 8] {
        [self.fault.take(), None, None, None, None, None, None, None]
    }
}
struct Gr { runlist: u8, fail: bool }
impl Gr {
    fn init(&mut self, _: &mut Gpu<'_>, _: &mut (), _: &()) -> Result<()> {
        if self.fail { Err(GpuError) } else { Ok(()) }
    }
    fn init_prepared(&mut self, _: &mut Gpu<'_>, _: &()) -> Result<()> {
        if self.fail { Err(GpuError) } else { Ok(()) }
    }
}
struct Pmu { fail: bool }
impl Pmu {
    fn bootstrap(&mut self, _: &Gpu<'_>) -> Result<()> {
        if self.fail { Err(GpuError) } else { Ok(()) }
    }
}
enum Bootstrap { Sec2(()), Pmu(Pmu) }
struct Chan { error: u32, inst: u64, ce: bool }
#[derive(Clone, Copy)]
enum FifoFault { Mmu { inst: u64, unit: u32 }, Pbdma(u32), CtxswTimeout }
const MAX_CHANNELS: usize = 3;
fn chid(i: usize) -> u32 { i as u32 + 1 }
mod gpu {
    pub fn wait(_: &super::Platform, _: &str, _: u32, f: impl FnOnce() -> bool) -> super::Result<()> {
        if f() { Ok(()) } else { Err(super::GpuError) }
    }
}
struct Device<'a> {
    g: Gpu<'a>, gr: Gr, bootstrap: Bootstrap, fw: &'a (),
    chans: [Option<Chan>; MAX_CHANNELS], ce: Option<(u8, Option<u8>)>, power_failed: bool, suspended: bool,
    recoveries: u32, submitted_runlists: u32,
}
impl Device<'_> {
    fn runlist_write(&mut self) { self.submitted_runlists += 1; }
    fn poll_pmu(&mut self) -> Result<()> { Ok(()) }
    fn ctxsw_timeout_culprit(&mut self) -> Option<usize> { Some(0) }
    IS_CE
    BITS
    WAIT
    LATCH
    RECOVER
    SERVICE
}
fn main() {
    // Both boot paths; both fault-only and GR-reset recovery; each failure boundary.
    let mut checked = 0;
    for (pmu, ce) in [(false, false), (true, false), (false, true), (true, true)] {
        for reset in [false, true] {
            for fault in 0..4 {
                // A bootstrap failure is meaningful only for the PMU/reset path.
                for boot_fail in [false, true] {
                    if boot_fail && (!pmu || !reset || fault != 0) { continue; }
                    let p = Platform { logs: RefCell::new(Vec::new()) };
                    let mut d = Device {
                        g: Gpu { p: &p, blocked: Cell::new(0), writes: RefCell::new(Vec::new()),
                            stuck_preempt: fault == 2, stuck_runlist: fault == 3, last_runlist: if ce { 5 } else { 2 }, engine_resets: Cell::new(0),
                            fault: Cell::new(None), interrupts: Cell::new(0) },
                        gr: Gr { runlist: 2, fail: fault == 1 },
                        bootstrap: if pmu { Bootstrap::Pmu(Pmu { fail: boot_fail }) } else { Bootstrap::Sec2(()) },
                        fw: &(), chans: [Some(Chan { error: 0, inst: 4096, ce }), Some(Chan { error: 7, inst: 8192, ce: false }), None], ce: if ce { Some((5, Some(21))) } else { None },
                        power_failed: false, suspended: false, recoveries: 0, submitted_runlists: 0,
                    };
                    d.recover(reset, ce);
                    let failed_reset = reset && (fault == 1 || boot_fail);
                    let failed = failed_reset || fault >= 2;
                    assert_eq!(d.power_failed, failed, "pmu={pmu} reset={reset} fault={fault} boot_fail={boot_fail}");
                    let both = if ce { 0x24 } else { 4 };
                    assert_eq!(d.g.blocked.get(), if failed { both } else { 0 });
                    assert_eq!(d.g.engine_resets.get(), if ce && !failed_reset { 1 << 21 } else { 0 });
                    if failed {
                        assert!(d.chans.iter().flatten().all(|c| c.error == 0x4000_0000));
                        assert!(p.logs.borrow().iter().any(|s| s.contains("cold restart required")));
                        if fault != 3 {
                            assert_eq!(d.submitted_runlists, 0);
                            assert!(!d.g.writes.borrow().contains(&(0x2630, 0)));
                            assert_eq!(d.recoveries, 0);
                        }
                        // A second notification must not publish more hardware writes.
                        let n = d.g.writes.borrow().len();
                        d.device_fault(GpuError);
                        assert_eq!(d.g.writes.borrow().len(), n);
                    } else {
                        assert_eq!(d.chans[0].as_ref().unwrap().error, 0);
                        assert_eq!(d.chans[1].as_ref().unwrap().error, 7);
                        assert_eq!(d.recoveries, 1);
                        assert_eq!(d.submitted_runlists, 1);
                    }
                    // Exercise the real interrupt-service caller: no further FIFO
                    // polling or hardware writes once recovery latches a failure.
                    if failed {
                        d.power_failed = false;
                        d.chans[0].as_mut().unwrap().error = 0;
                        d.g.interrupts.set(0);
                        d.g.fault.set(Some(if failed_reset {
                            if pmu { FifoFault::Mmu { inst: 4096, unit: 0 } } else { FifoFault::CtxswTimeout }
                        } else { FifoFault::Pbdma(1) }));
                        assert_ne!(d.service() & 0x4000_0000, 0);
                        assert!(d.power_failed);
                        assert_eq!(d.g.interrupts.get(), if fault == 3 { 2 } else { 1 });
                        let n = d.g.writes.borrow().len();
                        assert_eq!(d.service(), 0x4000_0000);
                        assert_eq!(d.g.writes.borrow().len(), n);
                    }
                    checked += 1;
                    println!("PASS pmu={pmu} copy_engine={ce} reset={reset} fault={fault} boot_fail={boot_fail} latched={failed}");
                }
            }
        }
    }
    assert_eq!(checked, 34);
    println!("PASS {checked} actual Rust recovery/latch cases; failures block runlist and kill all client channels");
}
'''.replace("LATCH", method("device_fault")).replace("RECOVER", method("recover")).replace("SERVICE", method("service")).replace("IS_CE", method("is_ce")).replace("BITS", method("runlist_bits")).replace("WAIT", method("runlist_wait"))
(output / "recovery.rs").write_text(harness)
subprocess.run([os.environ.get("RUSTC", "rustc"), "--edition=2024", "-Dwarnings", "-Copt-level=1",
                str(output / "recovery.rs"), "-o", str(output / "recovery")], check=True)
subprocess.run([str(output / "recovery")], check=True, timeout=10)
