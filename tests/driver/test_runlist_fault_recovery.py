"""Compile the real runlist-update method; injected FIFO faults are CPU models only.

Usage: python3 tests/driver/test_runlist_fault_recovery.py REPO OUTPUT
"""
from pathlib import Path
import os
import subprocess
import sys

root, output = map(Path, sys.argv[1:])
output.mkdir(parents=True, exist_ok=True)
source = (root / 'rust/nvhw/src/device.rs').read_text()


def method(name):
    start = source.index('fn ' + name + '(')
    depth, end = 1, source.index('{', start) + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


harness = r'''
use std::cell::Cell;
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum GpuError { Gr(&'static str, u32), Timeout }
type Result<T> = std::result::Result<T, GpuError>;
struct Platform;
impl Platform { fn log(&self, _: std::fmt::Arguments<'_>) {} }
struct Gpu { p: Platform, pending: Cell<bool>, wait_fails: Option<u8>, fault: bool }
impl Gpu {
    fn runlist_wait(&self, rl: u8) -> Result<()> {
        // A scheduler fault arrives while the synchronous caller owns the lock.
        self.pending.set(self.fault);
        if self.wait_fails == Some(rl) { Err(GpuError::Timeout) } else { Ok(()) }
    }
    #[allow(dead_code)]
    fn fifo_intr(&self) -> u32 { 0 }
}
struct Gr { runlist: u8 }
struct Device {
    g: Gpu, gr: Gr, ce: Option<(u8, Option<u8>)>, recoveries: u32, power_failed: bool,
    fail_recovery: bool, writes: u32, services: u32,
}
impl Device {
    fn runlist_write(&mut self) { self.writes += 1; }
    fn service(&mut self) -> u32 {
        self.services += 1;
        if self.g.pending.replace(false) {
            if self.fail_recovery { self.power_failed = true; }
            else { self.recoveries += 1; }
        }
        0
    }
    UPDATE
}
fn main() {
    let mut checked = 0;
    for (ce, wait_fails) in [(None, None), (None, Some(0)), (Some((5, None)), None), (Some((5, None)), Some(0)), (Some((5, None)), Some(5))] {
        for fault in [false, true] {
            for fail_recovery in [false, true] {
                let mut d = Device { g: Gpu { p: Platform, pending: Cell::new(false), wait_fails, fault },
                    gr: Gr { runlist: 0 }, ce, recoveries: 0, power_failed: false,
                    fail_recovery, writes: 0, services: 0 };
                let result = d.runlist_update();
                let success = if fault { !fail_recovery } else { wait_fails.is_none() };
                assert_eq!(result.is_ok(), success, "wait_fails={wait_fails:?} fault={fault} fail_recovery={fail_recovery}");
                assert_eq!(d.writes, 1);
                assert_eq!(d.services, 1);
                assert!(!d.g.pending.get());
                assert_eq!(d.power_failed, fault && fail_recovery);
                assert_eq!(d.recoveries, u32::from(fault && !fail_recovery));
                checked += 1;
                println!("PASS copy_engine={} wait_fails={wait_fails:?} fault={fault} fail_recovery={fail_recovery} result={result:?}", ce.is_some());
            }
        }
    }
    assert_eq!(checked, 20);
}
'''.replace('UPDATE', method('runlist_update') + '\n' + method('runlist_wait'))
(output / 'runlist.rs').write_text(harness)
subprocess.run([os.environ.get('RUSTC', 'rustc'), '--edition=2024', '-Adead_code',
                str(output / 'runlist.rs'), '-o', str(output / 'runlist')], check=True)
subprocess.run([str(output / 'runlist')], check=True)
