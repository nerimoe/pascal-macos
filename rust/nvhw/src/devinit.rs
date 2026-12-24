//! VBIOS devinit on the PMU (GM200+/GP10x), as nouveau's
//! `subdev/devinit/gm200.c` (gm200_devinit_post + gm200_devinit_preos):
//!
//! 1. reset the PMU falcon;
//! 2. upload the VBIOS DEVINIT application (PMU table type 0x04): non-secure
//!    boot loader, secure code, data;
//! 3. upload the opcode tables and boot scripts named by BIT 'I' into DMEM at
//!    the addresses the application's argument block points to;
//! 4. set MAILBOX0 = 0x5000, start the falcon and wait (2 s) for MAILBOX0
//!    bit 13;
//! 5. load and start the PRE_OS application (type 0x01), which keeps
//!    looking after thermals until a real PMU firmware runs.
//!
//! All BAR0 writes go to the PMU falcon (0x10a000..0x10afff); the boot
//! scripts themselves are executed by the falcon.

use crate::falcon::{Falcon, FalconError, MAILBOX0, PMU_BASE};
use crate::io::Env;
use crate::regs;
use crate::vbios::{MmioWrite, PMU_APP_DEVINIT, PMU_APP_PRE_OS, PmuApp, Vbios, VbiosError};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DevinitError {
    Vbios(VbiosError),
    Falcon(FalconError),
    /// MAILBOX0 bit 13 not set within the timeout; carries MAILBOX0.
    Timeout(u32),
}

impl From<VbiosError> for DevinitError {
    fn from(e: VbiosError) -> Self {
        Self::Vbios(e)
    }
}

impl From<FalconError> for DevinitError {
    fn from(e: FalconError) -> Self {
        Self::Falcon(e)
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct DevinitReport {
    pub already_posted: bool,
    pub tables_dmem: u32,
    pub scripts_dmem: u32,
    pub mailbox0_final: u32,
    pub wait_ms: u32,
    pub preos_started: bool,
}

const MBOX_RUN: u32 = 0x0000_5000;
const MBOX_DONE: u32 = 0x0000_2000;

pub fn needs_post<M: MmioWrite + ?Sized>(bar0: &M) -> bool {
    bar0.rd32(regs::DEVINIT_STATUS) & regs::DEVINIT_STATUS_DONE == 0
}

fn load_app<M, E>(pmu: &Falcon<'_, M>, env: &E, vb: &Vbios<'_>, app: &PmuApp) -> Result<(), DevinitError>
where
    M: MmioWrite + ?Sized,
    E: Env + ?Sized,
{
    pmu.reset(env)?;
    pmu.load_imem(app.boot_addr_pmu, vb.slice(app.boot_addr, app.boot_size)?, false);
    pmu.load_imem(app.code_addr_pmu, vb.slice(app.code_addr, app.code_size)?, true);
    pmu.load_dmem(app.data_addr_pmu, vb.slice(app.data_addr, app.data_size)?);
    Ok(())
}

/// pmu_args: the DMEM word at `argp` points at an argument block; return the
/// DMEM address stored `argi` bytes into it.
fn pmu_args<M: MmioWrite + ?Sized>(pmu: &Falcon<'_, M>, argp: u32, argi: u32) -> u32 {
    let block = pmu.read_dmem32(argp);
    pmu.read_dmem32(block.wrapping_add(argi))
}

/// Runs devinit if the GPU is not POSTed. `force` runs it regardless.
pub fn post<M, E>(bar0: &M, env: &E, vb: &Vbios<'_>, force: bool) -> Result<DevinitReport, DevinitError>
where
    M: MmioWrite + ?Sized,
    E: Env + ?Sized,
{
    post_with_scripts(bar0, env, vb, force, None)
}

/// As `post`, but uploads `scripts` instead of the VBIOS boot-script region (lab experiments: the
/// region is copied to DMEM as is, so a modified copy may be longer than the original).
pub fn post_with_scripts<M, E>(
    bar0: &M,
    env: &E,
    vb: &Vbios<'_>,
    force: bool,
    scripts: Option<&[u8]>,
) -> Result<DevinitReport, DevinitError>
where
    M: MmioWrite + ?Sized,
    E: Env + ?Sized,
{
    post_inner(bar0, env, vb, force, scripts, true)
}

/// VFIO PMU handoff experiment: native RM does not start the VBIOS PRE_OS app.
pub fn post_for_pmu<M: MmioWrite + ?Sized, E: Env + ?Sized>(bar0: &M, env: &E, vb: &Vbios<'_>) -> Result<DevinitReport, DevinitError> {
    let (line, inverted) = vb.thermal_alert_gpio()?;
    let rep = post_inner(bar0, env, vb, false, None, false)?;
    // DEVINIT leaves this input driving its inactive level; RM restores it before PMU.
    let pin = 0xd610 + u32::from(line) * 4;
    bar0.wr32(pin, (bar0.rd32(pin) & !0x3000) | (u32::from(inverted) << 12));
    bar0.wr32(0xd794, 0x100 | (u32::from(inverted) << 9) | u32::from(line));
    bar0.wr32(0xd604, bar0.rd32(0xd604) | 1);
    bar0.rd32(0xd604);
    env.log(format_args!("devinit: restored THERMAL_ALERT GPIO {line}, inverted {inverted}, pin {:#x}, route {:#x}", bar0.rd32(pin), bar0.rd32(0xd794)));
    Ok(rep)
}

fn post_inner<M: MmioWrite + ?Sized, E: Env + ?Sized>(bar0: &M, env: &E, vb: &Vbios<'_>, force: bool,
    scripts: Option<&[u8]>, preos: bool) -> Result<DevinitReport, DevinitError> {
    let mut rep = DevinitReport::default();
    let tables = vb.init_tables()?;
    let devinit = vb.pmu_app(PMU_APP_DEVINIT)?;

    if !needs_post(bar0) && !force {
        rep.already_posted = true;
        env.log(format_args!("devinit: GPU already POSTed, skipping"));
        return Ok(rep);
    }

    let pmu = Falcon::new(bar0, PMU_BASE);
    let hw = pmu.hwcfg();
    env.log(format_args!(
        "devinit: PMU falcon v{} secret {} imem {:#x} dmem {:#x}",
        hw.version, hw.secret, hw.imem_bytes, hw.dmem_bytes
    ));

    load_app(&pmu, env, vb, &devinit)?;
    env.log(format_args!(
        "devinit: DEVINIT app loaded (boot {:#x}, code {:#x}, data {:#x} bytes)",
        devinit.boot_size, devinit.code_size, devinit.data_size
    ));

    let args = devinit.args_addr_pmu;
    rep.tables_dmem = pmu_args(&pmu, args + 0x08, 0x08);
    pmu.load_dmem(rep.tables_dmem, vb.slice(tables.tables, tables.tables_len)?);
    rep.scripts_dmem = pmu_args(&pmu, args + 0x08, 0x10);
    let script_bytes = match scripts {
        Some(s) => s,
        None => vb.slice(tables.scripts, tables.scripts_len)?,
    };
    pmu.load_dmem(rep.scripts_dmem, script_bytes);
    env.log(format_args!(
        "devinit: opcode tables -> dmem {:#x}, boot scripts -> dmem {:#x} ({} bytes{})",
        rep.tables_dmem,
        rep.scripts_dmem,
        script_bytes.len(),
        if scripts.is_some() { ", replaced" } else { "" }
    ));
    {
        let block = pmu.read_dmem32(args + 0x08);
        let mut w = [0u32; 8];
        for (i, v) in w.iter_mut().enumerate() {
            *v = pmu.read_dmem32(block + 4 * i as u32);
        }
        env.log(format_args!("devinit: argument block @dmem {block:#x}: {w:x?}"));
    }

    // Native RM starts DEVINIT with mailbox 0; nouveau uses 0x5000.
    pmu.wr(MAILBOX0, if preos { MBOX_RUN } else { 0 });
    pmu.start(devinit.init_addr_pmu);
    let mut done = false;
    while rep.wait_ms < 2000 {
        rep.mailbox0_final = pmu.rd(MAILBOX0);
        if rep.mailbox0_final & MBOX_DONE != 0 {
            done = true;
            break;
        }
        env.sleep_ms(1);
        rep.wait_ms += 1;
    }
    env.log(format_args!(
        "devinit: {} after ~{} ms, MAILBOX0 {:#010x}",
        if done { "finished" } else { "TIMED OUT" },
        rep.wait_ms,
        rep.mailbox0_final
    ));
    if !done {
        return Err(DevinitError::Timeout(rep.mailbox0_final));
    }

    if !preos { return Ok(rep); }
    // gm200_devinit_preos: optional, failures are not fatal
    if let Ok(preos) = vb.pmu_app(PMU_APP_PRE_OS) {
        match load_app(&pmu, env, vb, &preos) {
            Ok(()) => {
                pmu.start(preos.init_addr_pmu);
                rep.preos_started = true;
                env.log(format_args!("devinit: PRE_OS app started"));
            }
            Err(e) => env.log(format_args!("devinit: PRE_OS not started: {e:?}")),
        }
    }
    Ok(rep)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::falcon::tests::{FakeGpu, NoEnv};
    use crate::falcon::{CPUCTL, DMEMC0};
    use crate::io::Mmio;

    #[test]
    fn devinit_on_real_image_drives_the_pmu_like_nouveau() {
        let Some(img) = std::env::var("NVHW_VBIOS").ok().and_then(|p| std::fs::read(p).ok()) else {
            return;
        };
        let vb = Vbios::new(&img).unwrap();
        let app = vb.pmu_app(PMU_APP_DEVINIT).unwrap();
        let gpu = FakeGpu::default();
        gpu.regs.borrow_mut().insert(0, 0x1380_00a1);
        // The argument block lives in the uploaded DATA image: DMEM[args+8]
        // points at a block whose +0x08/+0x10 words are the table/script
        // destinations (pmu_args).
        let d = vb.slice(app.data_addr, app.data_size).unwrap();
        let w = |o: u32| u32::from_le_bytes(d[o as usize..o as usize + 4].try_into().unwrap());
        let block = w(app.args_addr_pmu + 8) - app.data_addr_pmu;
        let (tab, scr) = (w(block + 8), w(block + 0x10));
        std::println!("args block @dmem {:#x}: tables -> {tab:#x}, scripts -> {scr:#x}", block);

        let rep = post(&gpu, &NoEnv, &vb, true).unwrap();
        assert_eq!((rep.tables_dmem, rep.scripts_dmem), (tab, scr));
        assert!(tab >= app.data_size && scr >= tab + vb.init_tables().unwrap().tables_len);
        assert!(rep.preos_started);
        // every write landed in the PMU falcon's window
        assert!(gpu.writes.borrow().iter().all(|(o, _)| (0x10a000..0x10b000).contains(o)));
        // the boot scripts' first word is where the args said
        let it = vb.init_tables().unwrap();
        let s = vb.slice(it.scripts, 4).unwrap();
        // (PRE_OS later reuses that DMEM, so check the write sequence instead)
        let w = gpu.writes.borrow();
        let i = w.iter().position(|&x| x == (PMU_BASE + DMEMC0, 0x0100_0000 | scr)).expect("scripts upload");
        assert_eq!(w[i + 1], (PMU_BASE + crate::falcon::DMEMD0, u32::from_le_bytes([s[0], s[1], s[2], s[3]])));
        drop(w);
        // CPU started twice (DEVINIT, PRE_OS)
        let starts = gpu.writes.borrow().iter().filter(|(o, v)| *o == PMU_BASE + CPUCTL && *v == 2).count();
        assert_eq!(starts, 2);
        let _ = (gpu.rd32(PMU_BASE + DMEMC0), DMEMC0);
        let gpu = FakeGpu::default();
        gpu.regs.borrow_mut().insert(0, 0x1380_00a1);
        let rep = post_inner(&gpu, &NoEnv, &vb, true, None, false).unwrap();
        assert!(!rep.preos_started);
        assert!(gpu.writes.borrow().contains(&(PMU_BASE + MAILBOX0, 0)));
        assert_eq!(gpu.writes.borrow().iter().filter(|(o, v)| *o == PMU_BASE + CPUCTL && *v == 2).count(), 1);
        assert_eq!(vb.thermal_alert_gpio(), Ok((9, true)));
        let gpu = FakeGpu::default();
        gpu.regs.borrow_mut().insert(0xd634, 0xb000);
        post_for_pmu(&gpu, &NoEnv, &vb).unwrap();
        assert!(gpu.writes.borrow().contains(&(0xd634, 0x9000)));
        assert!(gpu.writes.borrow().contains(&(0xd794, 0x309)));
        assert_eq!(gpu.writes.borrow().last(), Some(&(0xd604, 1)));
        let mut bad = img.clone();
        bad[0x4bf1] = 0x40;
        assert_eq!(Vbios::new(&bad).unwrap().thermal_alert_gpio(), Err(VbiosError::BadThermalGpio));
        let mut bad = img.clone();
        bad[0x4bf1 + 6 + 9 * 5 + 4] = 0x4f; // output pin cannot be accepted as an input
        assert_eq!(Vbios::new(&bad).unwrap().thermal_alert_gpio(), Err(VbiosError::BadThermalGpio));
    }

    #[test]
    fn already_posted_is_left_alone() {
        let Some(img) = std::env::var("NVHW_VBIOS").ok().and_then(|p| std::fs::read(p).ok()) else {
            return;
        };
        let vb = Vbios::new(&img).unwrap();
        let gpu = FakeGpu::default();
        gpu.regs.borrow_mut().insert(regs::DEVINIT_STATUS, 2);
        let rep = post(&gpu, &NoEnv, &vb, false).unwrap();
        assert!(rep.already_posted);
        assert!(gpu.writes.borrow().is_empty());
    }
}
