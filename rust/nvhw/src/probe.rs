//! PascalProbe: read-only identification of the GPU behind a PCI function.
//!
//! Publishes everything through a [`Sink`]; returns a summary the caller can
//! act on. Nothing here writes to the device.

use core::fmt::Write;

use crate::chip::ChipId;
use crate::io::{Env, Mmio, PciConfig, Sink, StackStr};
use crate::pci::{self, CapKind};
use crate::regs;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Report {
    pub vendor: u16,
    pub device: u16,
    pub chip: Option<ChipId>,
    pub devinit_done: Option<bool>,
    pub vram_bytes: Option<u64>,
    pub timer_delta_ns: Option<u64>,
    pub mirror_matches: bool,
}

pub fn probe_config<P, E, S>(cfg: &P, env: &E, sink: &mut S) -> Report
where
    P: PciConfig + ?Sized,
    E: Env + ?Sized,
    S: Sink + ?Sized,
{
    let id = cfg.read32(0x00);
    let cmdsts = cfg.read32(0x04);
    let class = cfg.read32(0x08);
    let subsys = cfg.read32(0x2c);
    let vendor = (id & 0xffff) as u16;
    let device = (id >> 16) as u16;

    sink.num("Config/VendorID", vendor.into(), 16);
    sink.num("Config/DeviceID", device.into(), 16);
    sink.num("Config/SubsystemVendorID", (subsys & 0xffff).into(), 16);
    sink.num("Config/SubsystemID", (subsys >> 16).into(), 16);
    sink.num("Config/RevisionID", (class & 0xff).into(), 8);
    sink.num("Config/ClassCode", (class >> 8).into(), 32);
    sink.num("Config/Command", (cmdsts & 0xffff).into(), 16);
    sink.num("Config/Status", (cmdsts >> 16).into(), 16);
    sink.num("Config/HeaderType", cfg.read8(0x0e).into(), 8);
    sink.num("Config/InterruptPin", cfg.read8(0x3d).into(), 8);

    let mut key = StackStr::<48>::new();
    for i in 0..6u16 {
        key.clear();
        let _ = write!(key, "Config/RawBAR{i}");
        sink.num(key.as_str(), cfg.read32(0x10 + 4 * i).into(), 32);
    }

    env.log(format_args!(
        "PCI id {vendor:04x}:{device:04x} subsys {:04x}:{:04x} rev {:02x} class {:06x} cmd {:04x} sts {:04x}",
        subsys & 0xffff,
        subsys >> 16,
        class & 0xff,
        class >> 8,
        cmdsts & 0xffff,
        cmdsts >> 16
    ));

    let mut n = 0u32;
    let mut val = StackStr::<24>::new();
    pci::capabilities(cfg, |c| {
        key.clear();
        val.clear();
        let _ = write!(key, "Capabilities/{n:02}");
        let _ = match c.kind {
            CapKind::Standard => write!(val, "std:{:02x}@{:02x}", c.id, c.offset),
            CapKind::Extended => write!(val, "ext:{:04x}@{:03x}", c.id, c.offset),
        };
        sink.text(key.as_str(), val.as_str());
        env.log(format_args!("cap {}", val.as_str()));
        n += 1;
    });

    if let Some(l) = pci::link_status(cfg) {
        sink.num("PCIe/LinkSpeed", l.speed.into(), 8);
        sink.num("PCIe/LinkWidth", l.width.into(), 8);
        env.log(format_args!("PCIe link gen{} x{}", l.speed, l.width));
    }
    if let Some(d) = pci::power_state(cfg) {
        sink.num("PCIe/DState", d.into(), 8);
        env.log(format_args!("power state D{d}"));
    }

    Report { vendor, device, ..Report::default() }
}

/// Reads [`regs::PROBE_REGS`] and samples PTIMER twice, `sleep_ms` apart.
pub fn probe_mmio<M, E, S>(bar0: &M, env: &E, sink: &mut S, report: &mut Report)
where
    M: Mmio + ?Sized,
    E: Env + ?Sized,
    S: Sink + ?Sized,
{
    let mut key = StackStr::<48>::new();
    for &(off, name) in regs::PROBE_REGS {
        if u64::from(off) + 4 > bar0.len() {
            continue;
        }
        let v = bar0.rd32(off);
        key.clear();
        let _ = write!(key, "Registers/{name}");
        sink.num(key.as_str(), v.into(), 32);
        env.log(format_args!("{name:<24} [{off:#08x}] = {v:#010x}"));
    }

    let t1 = read_timer(bar0);
    env.sleep_ms(10);
    let t2 = read_timer(bar0);
    sink.num("Registers/PTIMER_T1", t1, 64);
    sink.num("Registers/PTIMER_T2", t2, 64);
    report.timer_delta_ns = t2.checked_sub(t1);
    env.log(format_args!("PTIMER {t1} -> {t2} (delta {:?} over ~10 ms)", report.timer_delta_ns));

    let boot0 = bar0.rd32(regs::PMC_BOOT_0);
    let chip = ChipId::from_boot0(boot0);
    report.chip = Some(chip);
    sink.num("Chipset", chip.chipset.into(), 16);
    sink.num("ChipRevision", chip.revision.into(), 8);
    sink.text("ChipName", chip.name());

    let mirror = bar0.rd32(regs::PCFG_MIRROR);
    report.mirror_matches =
        mirror == (u32::from(report.device) << 16 | u32::from(report.vendor));

    let devinit = bar0.rd32(regs::DEVINIT_STATUS);
    if !regs::is_priv_error(devinit) {
        let done = devinit & regs::DEVINIT_STATUS_DONE != 0;
        report.devinit_done = Some(done);
        sink.flag("DevinitDone", done);
    }

    let range = bar0.rd32(regs::FB_MMU_LOCAL_MEMORY_RANGE);
    if !regs::is_priv_error(range) && range != 0 {
        let bytes = regs::vidmem_size(range);
        report.vram_bytes = Some(bytes);
        sink.num("VRAMBytes", bytes, 64);
    }

    let disp = bar0.rd32(regs::FUSE_DISP_DISABLE);
    if !regs::is_priv_error(disp) {
        sink.flag("DisplayFusedOff", disp & 1 != 0);
    }

    env.log(format_args!(
        "chipset {:#05x} ({}) rev {:#04x}; devinit {}; VRAM {} MiB; BAR0 mirror {}",
        chip.chipset,
        chip.name(),
        chip.revision,
        match report.devinit_done {
            Some(true) => "done",
            Some(false) => "NOT done",
            None => "unreadable",
        },
        report.vram_bytes.map(|b| b >> 20).unwrap_or(0),
        if report.mirror_matches { "ok" } else { "MISMATCH" }
    ));
    sink.flag("MMIO", true);
}

pub(crate) fn read_timer<M: Mmio + ?Sized>(bar0: &M) -> u64 {
    // re-read the high word so a carry between the two reads is caught
    loop {
        let hi = bar0.rd32(regs::PTIMER_TIME_1);
        let lo = bar0.rd32(regs::PTIMER_TIME_0);
        if bar0.rd32(regs::PTIMER_TIME_1) == hi {
            return (u64::from(hi) << 32) | u64::from(lo);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pci::tests::FakeCfg;
    use core::cell::Cell;
    use core::fmt;
    use std::collections::BTreeMap;
    use std::string::{String, ToString};

    struct FakeBar {
        now: Cell<u64>,
    }

    impl Mmio for FakeBar {
        fn rd32(&self, off: u32) -> u32 {
            match off {
                regs::PMC_BOOT_0 => 0x1380_00a1,
                regs::PCFG_MIRROR => 0x1d13_10de,
                regs::DEVINIT_STATUS => 0x2,
                regs::FB_MMU_LOCAL_MEMORY_RANGE => (2 << 4) | 10,
                regs::FUSE_DISP_DISABLE => 1,
                regs::PTIMER_TIME_0 => self.now.get() as u32,
                regs::PTIMER_TIME_1 => (self.now.get() >> 32) as u32,
                _ => 0,
            }
        }
        fn len(&self) -> u64 {
            16 << 20
        }
    }

    struct TestEnv<'a>(&'a FakeBar);
    impl Env for TestEnv<'_> {
        fn sleep_ms(&self, ms: u32) {
            self.0.now.set(self.0.now.get() + u64::from(ms) * 1_000_000);
        }
        fn log(&self, _: fmt::Arguments<'_>) {}
    }

    #[derive(Default)]
    struct MapSink(BTreeMap<String, String>);
    impl Sink for MapSink {
        fn num(&mut self, p: &str, v: u64, _: u8) {
            self.0.insert(p.into(), v.to_string());
        }
        fn text(&mut self, p: &str, v: &str) {
            self.0.insert(p.into(), v.into());
        }
        fn flag(&mut self, p: &str, v: bool) {
            self.0.insert(p.into(), v.to_string());
        }
    }

    #[test]
    fn full_probe_on_fake_mx250() {
        let bar = FakeBar { now: Cell::new(0xffff_fff0_0000) };
        let env = TestEnv(&bar);
        let mut sink = MapSink::default();
        let mut r = probe_config(&FakeCfg::mx250(), &env, &mut sink);
        probe_mmio(&bar, &env, &mut sink, &mut r);

        assert_eq!((r.vendor, r.device), (0x10de, 0x1d13));
        assert!(r.chip.unwrap().is_gp108());
        assert!(r.mirror_matches);
        assert_eq!(r.devinit_done, Some(true));
        assert_eq!(r.vram_bytes, Some(2 << 30));
        assert_eq!(r.timer_delta_ns, Some(10_000_000));
        assert_eq!(sink.0["ChipName"], "GP108");
        assert_eq!(sink.0["Capabilities/02"], "std:10@78");
        assert_eq!(sink.0["PCIe/LinkWidth"], "4");
        assert_eq!(sink.0["DisplayFusedOff"], "true");
    }
}
