//! Falcon microcontroller access over BAR0 (PMU, SEC2, ...).
//!
//! Register offsets are relative to the falcon's base and follow nouveau
//! `nvkm/falcon/{base,gm200,gp102}.c` and `subdev/devinit/gm200.c` (MIT).

use crate::io::Env;
use crate::vbios::MmioWrite;

/// PMU falcon base on GM200/GP10x.
pub const PMU_BASE: u32 = 0x10a000;

pub const IRQMCLR: u32 = 0x014;
pub const MAILBOX0: u32 = 0x040;
pub const ITFEN: u32 = 0x048;
pub const ENGCTL: u32 = 0x084;
pub const CPUCTL: u32 = 0x100;
pub const BOOTVEC: u32 = 0x104;
pub const HWCFG: u32 = 0x108;
pub const DMACTL: u32 = 0x10c;
pub const HWCFG1: u32 = 0x12c;
pub const IMEMC0: u32 = 0x180;
pub const IMEMD0: u32 = 0x184;
pub const IMEMT0: u32 = 0x188;
pub const DMEMC0: u32 = 0x1c0;
pub const DMEMD0: u32 = 0x1c4;
/// GP102+: engine reset (bit 0), pulsed by gp102_flcn_reset_eng.
pub const ENGINE_RESET: u32 = 0x3c0;

const MEMC_AUTOINC_WRITE: u32 = 0x0100_0000;
const IMEMC_SECURE: u32 = 0x1000_0000;
const CPUCTL_STARTCPU: u32 = 0x2;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FalconError {
    /// IMEM/DMEM scrubbing did not finish (DMACTL bits 1-2 stayed set).
    ScrubTimeout(u32),
    /// instance-block bind did not complete; carries F+0x0dc
    BindTimeout(u32),
    /// falcon did not halt; carries MAILBOX0
    HaltTimeout(u32),
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct HwConfig {
    pub version: u8,
    pub secret: u8,
    pub imem_bytes: u32,
    pub dmem_bytes: u32,
}

pub struct Falcon<'a, M: MmioWrite + ?Sized> {
    bar0: &'a M,
    base: u32,
}

impl<'a, M: MmioWrite + ?Sized> Falcon<'a, M> {
    pub fn new(bar0: &'a M, base: u32) -> Self {
        Self { bar0, base }
    }

    pub fn rd(&self, reg: u32) -> u32 {
        self.bar0.rd32(self.base + reg)
    }

    pub fn wr(&self, reg: u32, v: u32) {
        self.bar0.wr32(self.base + reg, v)
    }

    pub fn mask(&self, reg: u32, mask: u32, v: u32) {
        let cur = self.rd(reg);
        self.wr(reg, (cur & !mask) | v);
    }

    /// nvkm_falcon_oneinit's decode of HWCFG/HWCFG1.
    pub fn hwcfg(&self) -> HwConfig {
        let h1 = self.rd(HWCFG1);
        let h = self.rd(HWCFG);
        HwConfig {
            version: (h1 & 0xf) as u8,
            secret: ((h1 >> 4) & 3) as u8,
            imem_bytes: (h & 0x1ff) << 8,
            dmem_bytes: (h & 0x3fe00) >> 1,
        }
    }

    /// gm200_flcn_reset_wait_mem_scrubbing
    pub fn wait_scrub<E: Env + ?Sized>(&self, env: &E) -> Result<(), FalconError> {
        self.mask(MAILBOX0, 0, 0);
        for _ in 0..100 {
            if self.rd(DMACTL) & 0x6 == 0 {
                return Ok(());
            }
            env.delay_us(100);
        }
        Err(FalconError::ScrubTimeout(self.rd(DMACTL)))
    }

    /// gp102_flcn_reset_eng
    fn reset_eng<E: Env + ?Sized>(&self, env: &E) -> Result<(), FalconError> {
        self.mask(ENGINE_RESET, 1, 1);
        env.delay_us(10);
        self.mask(ENGINE_RESET, 1, 0);
        self.wait_scrub(env)
    }

    /// nvkm_falcon_reset for the GP102 PMU: gm200_flcn_disable then
    /// gm200_flcn_enable (no PMC reset on GP102, reset_eng instead).
    pub fn reset<E: Env + ?Sized>(&self, env: &E) -> Result<(), FalconError> {
        self.mask(ITFEN, 0x3, 0);
        self.wr(IRQMCLR, 0xffff_ffff);
        self.reset_eng(env)?;
        self.reset_eng(env)?;
        self.wait_scrub(env)?;
        self.wr(ENGCTL, self.bar0.rd32(0));
        Ok(())
    }

    /// pmu_code: IMEM upload through port 0 in 256-byte tagged blocks,
    /// zero-padded to a block boundary. Tags follow the IMEM address.
    pub fn load_imem(&self, imem_addr: u32, code: &[u8], secure: bool) {
        self.load_imem_tagged(imem_addr, imem_addr >> 8, code, secure)
    }

    /// IMEM upload whose first block gets virtual tag `tag` (BLs loaded at the
    /// top of IMEM but linked at a lower address).
    pub fn load_imem_tagged(&self, imem_addr: u32, tag: u32, code: &[u8], secure: bool) {
        self.wr(IMEMC0, MEMC_AUTOINC_WRITE | if secure { IMEMC_SECURE } else { 0 } | imem_addr);
        let mut i = 0u32;
        for w in code.chunks(4) {
            if i & 0xff == 0 {
                self.wr(IMEMT0, tag + (i >> 8));
            }
            self.wr(IMEMD0, le32(w));
            i += 4;
        }
        while i & 0xff != 0 {
            self.wr(IMEMD0, 0);
            i += 4;
        }
    }

    /// pmu_data: DMEM upload through port 0.
    pub fn load_dmem(&self, dmem_addr: u32, data: &[u8]) {
        self.wr(DMEMC0, MEMC_AUTOINC_WRITE | dmem_addr);
        for w in data.chunks(4) {
            self.wr(DMEMD0, le32(w));
        }
    }

    /// SEC2 EMEM (queues); `addr` is the EMEM offset.
    pub fn write_emem(&self, addr: u32, data: &[u8]) {
        self.wr(0xac0, MEMC_AUTOINC_WRITE | addr);
        for w in data.chunks(4) {
            self.wr(0xac4, le32(w));
        }
    }

    pub fn read_emem(&self, addr: u32, out: &mut [u8]) {
        self.wr(0xac0, (1 << 25) | addr);
        for w in out.chunks_mut(4) {
            let v = self.rd(0xac4).to_le_bytes();
            let n = w.len();
            w.copy_from_slice(&v[..n]);
        }
    }

    /// Writes "DMEM" addresses the way nouveau does: >= 0x01000000 is EMEM.
    pub fn write_dmem_or_emem(&self, addr: u32, data: &[u8]) {
        if addr >= 0x0100_0000 { self.write_emem(addr - 0x0100_0000, data) } else { self.load_dmem(addr, data) }
    }

    pub fn read_dmem_or_emem(&self, addr: u32, out: &mut [u8]) {
        if addr >= 0x0100_0000 {
            self.read_emem(addr - 0x0100_0000, out)
        } else {
            for (i, w) in out.chunks_mut(4).enumerate() {
                let v = self.read_dmem32(addr + 4 * i as u32).to_le_bytes();
                let n = w.len();
                w.copy_from_slice(&v[..n]);
            }
        }
    }

    pub fn read_dmem32(&self, dmem_addr: u32) -> u32 {
        self.wr(DMEMC0, dmem_addr);
        self.rd(DMEMD0)
    }

    /// gm200_flcn_disable + gm200_flcn_enable for a falcon with a PMC reset bit
    /// and gp102 engine reset (SEC2).
    pub fn reset_with_pmc<E: Env + ?Sized>(&self, env: &E, pmc_bit: u32) -> Result<(), FalconError> {
        self.mask(ITFEN, 0x3, 0);
        self.wr(IRQMCLR, 0xffff_ffff);
        let pmc = self.bar0.rd32(0x200);
        self.bar0.wr32(0x200, pmc & !pmc_bit);
        self.reset_eng(env)?;
        self.reset_eng(env)?;
        let pmc = self.bar0.rd32(0x200);
        self.bar0.wr32(0x200, pmc | pmc_bit);
        self.bar0.rd32(0x200);
        self.wait_scrub(env)?;
        self.wr(ENGCTL, self.bar0.rd32(0));
        Ok(())
    }

    /// gm200_flcn_fw_load's instance-block bind (target 0 = VRAM).
    pub fn bind_inst<E: Env + ?Sized>(&self, env: &E, inst: u64) -> Result<(), FalconError> {
        self.mask(ITFEN, 0x1, 0x1);
        if self.base == PMU_BASE {
            // PMU's FBIF has a different instance register from SEC2.
            for (i, cfg) in [4, 0, 4, 5, 6].iter().enumerate() { self.wr(0xe00 + i as u32 * 4, *cfg); }
            self.mask(0x090, 0x10000, 0x10000);
            self.wr(0x480, (1 << 30) | (inst >> 12) as u32);
        } else {
            self.mask(0x604, 0x7, 0x0);
            self.wr(0x054, (1 << 30) | (inst >> 12) as u32);
            self.mask(0x090, 0x10000, 0x10000);
            self.mask(0x0a4, 0x8, 0x8);
        }
        let mut ok = false;
        for _ in 0..1000 {
            if (self.base == PMU_BASE || self.rd(0x008) & 0x8 != 0) && (self.rd(0x0dc) >> 12) & 7 == 5 {
                ok = true;
                break;
            }
            env.delay_us(10);
        }
        if !ok {
            return Err(FalconError::BindTimeout(self.rd(0x0dc)));
        }
        self.mask(0x004, 0x8, 0x8);
        self.mask(0x058, 0x2, 0x2);
        for _ in 0..1000 {
            if (self.rd(0x0dc) >> 12) & 7 == 0 {
                return Ok(());
            }
            env.delay_us(10);
        }
        Err(FalconError::BindTimeout(self.rd(0x0dc)))
    }

    /// gm200_flcn_fw_boot: run until HALT, return MAILBOX0/1.
    pub fn boot_hs<E: Env + ?Sized>(&self, env: &E, boot_addr: u32) -> Result<(u32, u32), FalconError> {
        self.wr(MAILBOX0, 0xcafe_beef);
        self.wr(BOOTVEC, boot_addr);
        self.wr(CPUCTL, CPUCTL_STARTCPU);
        for _ in 0..20000 {
            if self.rd(CPUCTL) & 0x10 != 0 {
                return Ok((self.rd(MAILBOX0), self.rd(0x044)));
            }
            env.delay_us(100);
        }
        Err(FalconError::HaltTimeout(self.rd(MAILBOX0)))
    }

    /// nvkm_falcon_v1_start (resume an LS falcon prepared by ACR/SEC2).
    pub fn start_ls(&self) {
        if self.rd(CPUCTL) & 0x40 != 0 {
            self.wr(0x130, CPUCTL_STARTCPU);
        } else {
            self.wr(CPUCTL, CPUCTL_STARTCPU);
        }
    }

    /// TRACEPC entries for post-mortem logs.
    pub fn trace_pc(&self, out: &mut [u32]) -> usize {
        let n = (((self.rd(0x148) >> 16) & 0xff) as usize).min(out.len());
        for (i, o) in out[..n].iter_mut().enumerate() {
            self.wr(0x148, i as u32);
            *o = self.rd(0x14c);
        }
        n
    }

    /// pmu_exec
    pub fn start(&self, boot_vector: u32) {
        self.wr(BOOTVEC, boot_vector);
        self.wr(DMACTL, 0);
        self.wr(CPUCTL, CPUCTL_STARTCPU);
    }
}

fn le32(w: &[u8]) -> u32 {
    let mut b = [0u8; 4];
    b[..w.len()].copy_from_slice(w);
    u32::from_le_bytes(b)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::io::Mmio;
    use core::cell::RefCell;
    use core::fmt;
    use std::collections::BTreeMap;
    use std::vec::Vec;

    /// Register file that records writes and models just enough falcon
    /// behaviour: IMEM/DMEM ports with auto-increment, instant scrubbing.
    #[derive(Default)]
    pub struct FakeGpu {
        pub regs: RefCell<BTreeMap<u32, u32>>,
        pub writes: RefCell<Vec<(u32, u32)>>,
        pub imem: RefCell<BTreeMap<u32, u32>>,
        pub dmem: RefCell<BTreeMap<u32, u32>>,
        imem_ptr: RefCell<u32>,
        dmem_ptr: RefCell<u32>,
    }

    impl Mmio for FakeGpu {
        fn rd32(&self, off: u32) -> u32 {
            if off == PMU_BASE + DMEMD0 {
                let p = *self.dmem_ptr.borrow();
                return *self.dmem.borrow().get(&p).unwrap_or(&0);
            }
            *self.regs.borrow().get(&off).unwrap_or(&0)
        }
        fn len(&self) -> u64 {
            16 << 20
        }
    }

    impl MmioWrite for FakeGpu {
        fn wr32(&self, off: u32, v: u32) {
            self.writes.borrow_mut().push((off, v));
            match off.wrapping_sub(PMU_BASE) {
                IMEMC0 => *self.imem_ptr.borrow_mut() = v & 0xffff,
                IMEMD0 => {
                    let mut p = self.imem_ptr.borrow_mut();
                    self.imem.borrow_mut().insert(*p, v);
                    *p += 4;
                }
                DMEMC0 => *self.dmem_ptr.borrow_mut() = v & 0xffff,
                DMEMD0 => {
                    let mut p = self.dmem_ptr.borrow_mut();
                    self.dmem.borrow_mut().insert(*p, v);
                    if self.regs.borrow().get(&(PMU_BASE + DMEMC0)).copied().unwrap_or(0) & MEMC_AUTOINC_WRITE != 0 {
                        *p += 4;
                    }
                }
                _ => {}
            }
            self.regs.borrow_mut().insert(off, v);
            // a started falcon "finishes" at once: MAILBOX0 bit 13
            if off == PMU_BASE + CPUCTL && v & CPUCTL_STARTCPU != 0 {
                let mut r = self.regs.borrow_mut();
                let m = r.entry(PMU_BASE + MAILBOX0).or_insert(0);
                *m |= 0x2000;
            }
        }
    }

    pub struct NoEnv;
    impl Env for NoEnv {
        fn sleep_ms(&self, _: u32) {}
        fn delay_us(&self, _: u32) {}
        fn log(&self, _: fmt::Arguments<'_>) {}
    }

    #[test]
    fn imem_upload_is_padded_and_tagged() {
        let gpu = FakeGpu::default();
        let f = Falcon::new(&gpu, PMU_BASE);
        f.load_imem(0x100, &[1, 0, 0, 0, 2, 0, 0, 0], true);
        let w = gpu.writes.borrow();
        assert_eq!(w[0], (PMU_BASE + IMEMC0, 0x1100_0100));
        assert_eq!(w[1], (PMU_BASE + IMEMT0, 0x1));
        let data_writes = w.iter().filter(|(o, _)| *o == PMU_BASE + IMEMD0).count();
        assert_eq!(data_writes, 64, "padded to one 256-byte block");
        assert_eq!(gpu.imem.borrow()[&0x100], 1);
        assert_eq!(gpu.imem.borrow()[&0x104], 2);
    }

    #[test]
    fn reset_pulses_engine_reset_and_sets_engctl() {
        let gpu = FakeGpu::default();
        gpu.regs.borrow_mut().insert(0, 0x1380_00a1);
        Falcon::new(&gpu, PMU_BASE).reset(&NoEnv).unwrap();
        let w = gpu.writes.borrow();
        let pulses: Vec<u32> = w.iter().filter(|(o, _)| *o == PMU_BASE + ENGINE_RESET).map(|(_, v)| *v).collect();
        assert_eq!(pulses, [1, 0, 1, 0]);
        assert_eq!(*w.last().unwrap(), (PMU_BASE + ENGCTL, 0x1380_00a1));
    }

    #[test]
    fn instance_binding_uses_the_engine_specific_registers_and_reports_timeout() {
        for base in [PMU_BASE, 0x870000] {
            let gpu = FakeGpu::default();
            assert_eq!(Falcon::new(&gpu, base).bind_inst(&NoEnv, 0x12345000), Err(FalconError::BindTimeout(0)));
            let w = gpu.writes.borrow();
            let reg = if base == PMU_BASE { 0x480 } else { 0x054 };
            assert!(w.contains(&(base + reg, 0x40012345)));
            assert!(!w.iter().any(|&(a, _)| a == base + if base == PMU_BASE { 0x054 } else { 0x480 }));
            if base == PMU_BASE {
                for (off, val) in [(0xe00, 4), (0xe04, 0), (0xe08, 4), (0xe0c, 5), (0xe10, 6)] {
                    assert!(w.contains(&(base + off, val)));
                }
            }
        }
    }

    #[test]
    fn scrub_timeout_is_reported() {
        let gpu = FakeGpu::default();
        gpu.regs.borrow_mut().insert(PMU_BASE + DMACTL, 0x6);
        assert_eq!(Falcon::new(&gpu, PMU_BASE).reset(&NoEnv), Err(FalconError::ScrubTimeout(0x6)));
    }
}
