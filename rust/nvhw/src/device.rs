//! Driver state behind the user-client interface (include/pascal_gpu_uapi.h):
//! one bring-up, then address spaces, memory bindings and channels with
//! sequence-number fences. Callers serialise all calls (the kext holds a lock).

use crate::alloc::StaticCell;
use crate::fw::Firmware;
use crate::gpu::{Core, FifoFault, GpuError, Gpu, Result, Vmm, GPFIFO_ENTRIES, USERD_STRIDE};
use crate::gr::{Gr, KERNEL_VA_BASE, VA_CHAN_BASE};
use crate::sec2::Sec2;
use crate::platform::{DmaBuf, Platform};
use crate::push::Push;

/// One per user client: every process with a Metal device, whether it draws or not. Each has a channel at least.
pub const MAX_SPACES: usize = MAX_CHANNELS;
/// Channel ids 1..=MAX_CHANNELS; the kext tracks ownership in a 128-bit mask.
pub const MAX_CHANNELS: usize = 127;
/// User VAs: [USER_VA_START, KERNEL_VA_BASE)
pub const USER_VA_START: u64 = 0x10_0000;
const FENCE_SLOT: usize = 32;
/// PMC interrupt leaf 0 bits routed to MSI: PFIFO only.
const PMC_IRQ_MASK: u32 = 0x100;
const FENCE_RING: usize = 0x10000;
/// Power ticks (100 ms) a channel may hold GR without completing a submission.
const STALL_TICKS: u32 = 600;
/// PFIFO SCHED_ERROR, reported for a channel killed because it would not leave GR.
const HUNG: u32 = 0x100;
// BAR1 instance, USERD, MMU buffers/flush page, engine enables and GPU identity.
const SLEEP_REGS: [u32; 7] = [0x1704, 0x2254, 0x100c10, 0x100cc8, 0x100ccc, 0x200, 0];

#[derive(Clone, Copy)]
struct Space {
    vmm: Vmm,
}

struct Chan {
    space: usize,
    /// On the async copy engine's runlist, without a GR context.
    ce: bool,
    inst: u64,
    gpfifo: DmaBuf,
    /// fence page: u32 completed sequence at +0
    fence: DmaBuf,
    /// kernel push ring holding the fence releases
    kpush: DmaBuf,
    put: u32,
    seq: u64,
    ctx: (u64, u64),
    /// PFIFO interrupt bits of the error that killed this channel (0 = healthy)
    error: u32,
}

enum Bootstrap { Sec2(Sec2), Pmu(crate::pmu::Pmu) }

pub struct Device<'a, P: Platform + ?Sized> {
    pub g: Gpu<'a, P>,
    pub core: Core,
    pub gr: Gr,
    /// Signed firmware provider retained for GR recovery.
    bootstrap: Bootstrap,
    fw: &'a dyn Firmware,
    pub recoveries: u32,
    spaces: &'static mut [Option<Space>; MAX_SPACES],
    chans: &'static mut [Option<Chan>; MAX_CHANNELS],
    rl_flip: bool,
    /// Async copy engine: runlist, PMC_ENABLE bit. Its runlist holds `clearer` and the user copy channels.
    ce: Option<(u8, Option<u8>)>,
    ce_buf: u64,
    power: Option<crate::pmu::PowerPolicy>,
    power_failed: bool,
    suspended: bool,
    cold_prepared: bool,
    /// Channel errors at the cold sleep: `sleep_failed` overwrites them, `retry_cold` puts them back.
    cold_errors: [u32; MAX_CHANNELS],
    sleep_regs: [u32; 7],
    retention: u64,
    backup: crate::backup::VramBackup,
    mover: crate::gpu::Mover,
    /// `mover` while it clears user allocations: started by the first one, stopped for sleep.
    clearer: Option<crate::gpu::Moving>,
    clearer_failed: bool,
    /// GPU-timer ns during which a channel had unfinished work, sampled at each power update.
    busy_ns: u64,
    busy_mark: Option<(u64, bool)>,
    /// Channel on GR with unfinished work, its completed sequence and the ticks since that changed.
    stall: (u32, u64, u32),
}

static CHANS: StaticCell<[Option<Chan>; MAX_CHANNELS]> = StaticCell::new([const { None }; MAX_CHANNELS]);
static SPACES: StaticCell<[Option<Space>; MAX_SPACES]> = StaticCell::new([None; MAX_SPACES]);

/// Channel ids used for user channels (0 is kept for bring-up tests).
fn chid(i: usize) -> u32 {
    (i + 1) as u32
}

/// Without compression the GPU works as before, so a failure only leaves it off.
fn enable_compression<P: Platform + ?Sized>(g: &mut Gpu<'_, P>, pmu: &mut crate::pmu::Pmu) {
    let cbc = match pmu.wpr_range().and_then(|wpr| crate::cbc::Cbc::new(g, wpr.0)) {
        Ok(Some(c)) => c,
        Ok(None) => { g.p.log(format_args!("compression: off, unknown parameters")); return; }
        Err(e) => { g.p.log(format_args!("compression: off, no storage: {e:?}")); return; }
    };
    match pmu.write_cbc_base(g, cbc.base).and_then(|()| cbc.check_base(g))
        // Sleep needs the other two commands: better to learn here that they do not work.
        .and_then(|()| cbc.clear_all(g)).and_then(|()| cbc.clean(g)).and_then(|()| cbc.invalidate(g)) {
        Ok(()) => { cbc.log(g); g.cbc = Some(cbc); }
        // The storage stays reserved: the register may point at it.
        Err(e) => g.p.log(format_args!("compression: off: {e:?}")),
    }
}

/// Backs up all allocated VRAM except the protected region and the copy engine's own tables.
fn save_ranges<P: Platform + ?Sized>(backup: &mut crate::backup::VramBackup, g: &Gpu<'_, P>, path: &mut crate::backup::Path<'_, '_, P>,
    a: (u64, u64), b: (u64, u64)) -> Result<()> {
    let holes = if a.0 < b.0 { [a, b] } else { [b, a] };
    for r in g.allocated_vram() {
        let (mut at, end) = (r.start, r.start + r.len);
        for hole in holes.into_iter().chain([(end, end)]) {
            let stop = hole.0.min(end);
            if stop > at { backup.save(g, path, at, stop - at)?; }
            at = at.max(hole.1);
        }
    }
    Ok(())
}

impl<'a, P: Platform + ?Sized> Device<'a, P> {
    /// Full bring-up after devinit: core, ACR, SEC2, GR, golden context.
    pub fn bringup(p: &'a P, fwr: &'a dyn Firmware) -> Result<Self> {
        Self::bringup_inner(p, fwr, false)
    }

    /// Trace-matched MX250 runtime, enabled explicitly by the caller.
    pub fn bringup_pmu(p: &'a P, fwr: &'a dyn Firmware) -> Result<Self> {
        Self::bringup_inner(p, fwr, true)
    }

    fn bringup_inner(p: &'a P, fwr: &'a dyn Firmware, pmu: bool) -> Result<Self> {
        let mut g = Gpu::new(p)?;
        let core = g.core_init()?;
        let (bootstrap, mut gr) = if pmu {
            let (pmu, gr) = crate::pmu::Pmu::start(&mut g, fwr)?;
            (Bootstrap::Pmu(pmu), gr)
        } else {
            let acr = crate::acr::acr_load(&mut g, fwr)?;
            let mut sec2 = Sec2::start(&g, acr.sec2)?;
            let mut gr = Gr::oneinit(&mut g)?;
            gr.init(&mut g, &mut sec2, fwr)?;
            (Bootstrap::Sec2(sec2), gr)
        };
        let mut bootstrap = bootstrap;
        if let Bootstrap::Pmu(pmu) = &mut bootstrap { enable_compression(&mut g, pmu); }
        gr.prepare_golden(&mut g, fwr)?;
        p.log(format_args!("device: ready ({} MiB VRAM free)", g.vram_free() >> 20));
        let chans = unsafe { CHANS.get_mut() };
        for c in chans.iter_mut() {
            *c = None;
        }
        let spaces = unsafe { SPACES.get_mut() };
        spaces.fill(None);
        let retention = g.valloc(0x1000, 0x1000)?;
        let mover = crate::gpu::Mover::new(&mut g)?;
        let (ce, ce_buf) = (g.async_ce(), g.valloc(0x2000, 0x1000)?);
        Ok(Self { g, core, gr, bootstrap, fw: fwr, recoveries: 0, spaces, chans, rl_flip: false, ce, ce_buf,
            power: None, power_failed: false, suspended: false, cold_prepared: false, cold_errors: [0; MAX_CHANNELS], sleep_regs: [0; 7], retention,
            backup: crate::backup::VramBackup::new(), mover, clearer: None, clearer_failed: false, busy_ns: 0, busy_mark: None, stall: (0, 0, 0) })
    }

    /// Retained-power suspend only: preserve VRAM, PMU, MMU and channel objects.
    /// The shell freezes all clients under the same lock before calling this.
    pub fn suspend(&mut self) -> Result<()> {
        if self.suspended { return Ok(()); }
        if self.power_failed { return Err(GpuError::Gr("suspend on failed device", 0)); }
        let p = self.g.p;
        if crate::gpu::wait(p, "suspend fences", 2000, || {
            self.service();
            (0..MAX_CHANNELS).all(|i| !self.unfinished(i))
        }).is_err() && !self.power_failed {
            // Sleep cannot wait for long or endless work: its channels are lost, the GPU is not.
            let (mut gr, mut ce) = (false, false);
            for i in 0..MAX_CHANNELS {
                if !self.unfinished(i) { continue; }
                if self.is_ce(i) { ce = true } else { gr = true }
                p.log(format_args!("suspend: channel {} still busy, killing it", chid(i)));
                self.g.mask(0x800004 + chid(i) * 8, 0x800, 0x800);
                if let Some(c) = self.chans[i].as_mut() { c.error = HUNG; }
            }
            if gr { self.release_gr(); }
            self.recover(gr, ce);
        }
        if self.power_failed { return Err(GpuError::Gr("suspend PMU failed", 0)); }
        self.quiesce_channels(None)?;
        self.park_ce()?;
        if let Bootstrap::Pmu(pmu) = &mut self.bootstrap {
            pmu.set_core(&self.g, crate::pmu::CoreState::Idle)?;
            if self.power.is_some() { pmu.set_memory_idle(&self.g, self.fw, true)?; }
        }
        if let Some(cbc) = self.g.cbc {
            // The PMU's unload moves the base to 0: nothing may be left to write back then.
            cbc.clean(&self.g)?;
            cbc.invalidate(&self.g)?;
            self.g.flush_l2()?;
        }
        self.g.wr(0x180, u32::MAX);
        for (i, reg) in SLEEP_REGS.iter().enumerate() { self.sleep_regs[i] = self.g.rd(*reg); }
        self.g.vwr(self.retention, 0x7355_5350);
        self.g.vwr(self.retention + 4, 0x8caa_acaf);
        if self.g.vrd(self.retention) != 0x7355_5350 || self.g.vrd(self.retention + 4) != 0x8caa_acaf {
            return Err(GpuError::Gr("suspend retention write", 0));
        }
        self.g.flush_vram()?;
        self.suspended = true;
        p.log(format_args!("suspend: drained, preempted, interrupts masked; VRAM retention required"));
        Ok(())
    }

    fn is_ce(&self, i: usize) -> bool { self.chans[i].as_ref().is_some_and(|c| c.ce) }

    /// PFIFO 0x2630 bits of the runlists that carry user channels.
    fn runlist_bits(&self) -> u32 { (1 << self.gr.runlist) | self.ce.map_or(0, |(rl, _)| 1 << rl) }

    /// Drained and blocked channels leave the copy engine, which sleep backups then use alone.
    fn park_ce(&mut self) -> Result<()> {
        let Some((rl, _)) = self.ce else { return Ok(()) };
        self.g.mask(0x2630, 1 << rl, 0);
        match self.clearer.take() {
            Some(m) => m.stop(&self.g)?,
            None => self.g.runlist_commit(self.ce_buf, rl, 0)?,
        }
        for i in (0..MAX_CHANNELS).filter(|&i| self.is_ce(i)) {
            self.g.wr(0x2634, 0x0100_0000 | chid(i));
            crate::gpu::wait(self.g.p, "copy channel preempt", 500, || self.g.rd(0x2634) & 0x0010_0000 == 0)?;
        }
        Ok(())
    }

    fn unfinished(&self, i: usize) -> bool {
        self.chans[i].as_ref().is_some_and(|c| c.error == 0 && !self.completed(chid(i)).is_ok_and(|v| v == c.seq))
    }

    /// Blocks scheduling and preempts every channel, or those of one address space.
    fn quiesce_channels(&mut self, space: Option<usize>) -> Result<()> {
        // Block scheduling before preemption, so saved contexts cannot be reloaded.
        let bit = self.runlist_bits();
        self.g.mask(0x2630, bit, bit);
        let mut i = 0;
        while i < MAX_CHANNELS {
            if self.chans[i].as_ref().is_some_and(|c| c.error == 0 && space.is_none_or(|s| s == c.space)) && self.preempt(i, 2000)? {
                // Recovery unblocked the runlist: start over.
                self.g.mask(0x2630, bit, bit);
                i = 0;
                continue;
            }
            i += 1;
        }
        Ok(())
    }

    /// Takes a channel off GR. If GR will not let go, kills the channel that holds it and resets GR; true means that
    /// happened, so the runlist is running again. Another process's long dispatch gets 10 s to finish first.
    fn preempt(&mut self, i: usize, ms: u32) -> Result<bool> {
        let id = chid(i);
        let left = || self.g.rd(0x2634) & 0x0010_0000 == 0;
        self.g.wr(0x2634, 0x0100_0000 | id);
        if crate::gpu::wait(self.g.p, "preempt", ms, left).is_ok() { return Ok(false); }
        if self.is_ce(i) {
            self.g.p.log(format_args!("channel {id}: copy engine does not let go, killing it and resetting the engine"));
            if let Some(c) = self.chans[i].as_mut().filter(|c| c.error == 0) { c.error = HUNG; }
            self.g.mask(0x800004 + id * 8, 0x800, 0x800);
            self.recover(false, true);
            return if self.power_failed { Err(GpuError::Gr("hung copy channel could not be removed", id)) } else { Ok(true) };
        }
        let space = |i: usize| self.chans[i].as_ref().filter(|c| c.error == 0).map(|c| c.space);
        let holder = self.g.engine_chid(self.gr.engine_id).and_then(|h| (h as usize).checked_sub(1))
            .filter(|&h| h < MAX_CHANNELS && space(h).is_some()).unwrap_or(i);
        if space(holder) != space(i) {
            for _ in 0..80 {
                self.g.p.sleep_ms(100);
                if left() { return Ok(false); }
            }
        }
        self.g.p.log(format_args!("channel {id}: preempt timed out"));
        self.kill_hung(holder);
        if self.power_failed { Err(GpuError::Gr("hung channel could not be removed", id)) } else { Ok(true) }
    }

    /// Kills a channel whose work never leaves GR; the others keep running.
    fn kill_hung(&mut self, i: usize) {
        let id = chid(i);
        self.g.p.log(format_args!("channel {id}: hung, killing it and resetting GR"));
        if let Some(c) = self.chans[i].as_mut().filter(|c| c.error == 0) { c.error = HUNG; }
        self.g.mask(0x800004 + id * 8, 0x800, 0x800);
        self.release_gr();
        self.recover(true, false);
    }

    /// Called every power tick: nothing else notices a hung kernel while no other process needs GR.
    fn check_stall(&mut self) {
        let id = self.g.engine_chid(self.gr.engine_id).unwrap_or(0);
        let Some((i, seq)) = (id as usize).checked_sub(1).filter(|&i| i < MAX_CHANNELS)
            .and_then(|i| self.chans[i].as_ref().filter(|c| c.error == 0).map(|c| (i, c.seq))) else { self.stall = (0, 0, 0); return };
        let done = self.completed(id).unwrap_or(seq);
        if done == seq || (self.stall.0, self.stall.1) != (id, done) { self.stall = (id, done, 0); return; }
        self.stall.2 += 1;
        if self.stall.2 >= STALL_TICKS {
            self.stall = (0, 0, 0);
            self.kill_hung(i);
        }
    }

    /// Never reuse live allocations after a reset or loss of VRAM/MMU state.
    pub fn resume_check(&mut self) -> Result<()> {
        if !self.suspended || self.power_failed { return Err(GpuError::Gr("resume state", 0)); }
        for (i, reg) in SLEEP_REGS.iter().enumerate() {
            if self.g.rd(*reg) != self.sleep_regs[i] { return Err(GpuError::Gr("resume register state lost", *reg)); }
        }
        self.g.invalidate_pramin();
        if self.g.vrd(self.retention) != 0x7355_5350 || self.g.vrd(self.retention + 4) != 0x8caa_acaf {
            return Err(GpuError::Gr("resume VRAM lost", 0));
        }
        self.poll_pmu()
    }

    pub fn resume(&mut self) -> Result<()> {
        self.resume_check()?;
        self.runlist_write();
        self.g.mask(0x2630, self.runlist_bits(), 0);
        self.runlist_wait()?;
        self.g.fifo_intr();
        if self.power.is_some() { self.power = Some(crate::pmu::PowerPolicy::new()); }
        self.suspended = false;
        self.g.p.log(format_args!("resume: retained VRAM and register state verified; channels resumed"));
        Ok(())
    }

    /// Administrator qualification: rebootstrap secure state with original channels/VRAM.
    pub fn restart_pmu_probe(&mut self) -> Result<()> {
        self.unload_pmu_probe()?;
        let result = (|| {
            let Bootstrap::Pmu(pmu) = &mut self.bootstrap else {
                return Err(GpuError::Acr("PMU restart requires signed PMU", 0));
            };
            pmu.restart(&mut self.g, self.fw, &mut self.gr)?;
            // The lines came back with the rest of VRAM.
            if let Some(cbc) = self.g.cbc {
                pmu.write_cbc_base(&self.g, cbc.base)?;
                cbc.check_base(&self.g)?;
                self.g.flush_l2()?;
                cbc.invalidate(&self.g)?;
            }
            self.resume()
        })();
        if result.is_err() { self.sleep_failed(); }
        result
    }

    /// VFIO reset qualification: retain ownership, leave all user channels frozen.
    pub fn unload_pmu_probe(&mut self) -> Result<()> {
        self.resume_check()?;
        if self.power.is_none() { return Err(GpuError::Acr("PMU restart requires idle policy", 0)); }
        let result = (|| {
            let Bootstrap::Pmu(pmu) = &mut self.bootstrap else {
                return Err(GpuError::Acr("PMU restart requires signed PMU", 0));
            };
            pmu.secure_unload(&mut self.g, self.fw)?;
            self.g.flush_vram()
        })();
        if result.is_err() { self.sleep_failed(); }
        result
    }

    /// VFIO qualification after a successful whole-device reset and devinit.
    /// All owned VRAM must survive; poison retired GPFIFO entries to detect replay.
    pub fn restore_pmu_after_reset_probe(&mut self) -> Result<()> {
        if !self.suspended || self.power_failed || self.power.is_none()
            || self.g.rd(0) != self.sleep_regs[6] {
            return Err(GpuError::Gr("reset restore state", 0));
        }
        self.g.invalidate_pramin();
        if self.g.vrd(self.retention) != 0x7355_5350 || self.g.vrd(self.retention + 4) != 0x8caa_acaf {
            return Err(GpuError::Gr("reset restore VRAM lost", 0));
        }
        let result = (|| {
            self.g.core_restore(&self.core)?;
            self.g.mask(0x2630, 1 << self.gr.runlist, 1 << self.gr.runlist);
            let Bootstrap::Pmu(pmu) = &mut self.bootstrap else {
                return Err(GpuError::Acr("reset restore requires signed PMU", 0));
            };
            pmu.restart(&mut self.g, self.fw, &mut self.gr)?;
            // The lines came back with the rest of VRAM.
            if let Some(cbc) = self.g.cbc {
                pmu.write_cbc_base(&self.g, cbc.base)?;
                cbc.check_base(&self.g)?;
                self.g.flush_l2()?;
                cbc.invalidate(&self.g)?;
            }
            for space in self.spaces.iter().flatten() { space.vmm.invalidate(&self.g)?; }
            for (i, ch) in self.chans.iter().enumerate() {
                let Some(ch) = ch.as_ref().filter(|ch| ch.error == 0) else { continue; };
                if self.completed(chid(i))? != ch.seq { return Err(GpuError::Gr("reset restore undrained channel", chid(i))); }
                for slot in 0..GPFIFO_ENTRIES as usize {
                    ch.gpfifo.wr32(slot * 8, 0xdead_0000);
                    ch.gpfifo.wr32(slot * 8 + 4, 4 << 10);
                }
                self.g.wr(0x800000 + chid(i) * 8, 0x8000_0000 | (ch.inst >> 12) as u32);
                self.g.mask(0x800004 + chid(i) * 8, 0x400, 0x400);
                self.g.p.log(format_args!("reset restore: original channel {} rebound, put {} seq {}, retired GPFIFOs poisoned", chid(i), ch.put, ch.seq));
            }
            self.resume()
        })();
        if result.is_err() { self.sleep_failed(); }
        result
    }

    /// VFIO-only boundary check; never rewrite a marker after state may be lost.
    pub fn retention_probe(&self, phase: &str) -> Result<()> {
        self.g.invalidate_pramin();
        let words = [self.g.vrd(self.retention), self.g.vrd(self.retention + 4)];
        self.g.p.log(format_args!("retention probe {phase}: addr {:#x}, words {words:x?}", self.retention));
        if words != [0x7355_5350, 0x8caa_acaf] {
            return Err(GpuError::Gr("retention probe mismatch", 0));
        }
        Ok(())
    }

    pub fn save_vram_probe(&mut self) -> Result<()> {
        if !self.suspended || self.power_failed { return Err(GpuError::Gr("VRAM snapshot state", 0)); }
        let Bootstrap::Pmu(pmu) = &self.bootstrap else { return Err(GpuError::Acr("VRAM snapshot requires signed PMU", 0)); };
        let wpr = pmu.wpr_range()?;
        self.clear_vram_backup_probe()?;
        let started = self.timestamp();
        let by_engine = match self.mover.start(&mut self.g, &self.core) {
            Ok(m) => {
                let mut path = crate::backup::Path::Engine(m);
                let saved = save_ranges(&mut self.backup, &self.g, &mut path, wpr, self.mover.region());
                let crate::backup::Path::Engine(m) = path else { unreachable!() };
                saved.and(m.stop(&self.g))
            }
            Err(e) => Err(e),
        };
        let mut result = Ok(());
        if let Err(e) = by_engine {
            self.g.p.log(format_args!("VRAM kernel backup: copy engine failed ({e:?}), using the CPU"));
            self.clear_vram_backup_probe()?;
            let mut path = crate::backup::Path::Cpu(crate::gpu::Window::new(&self.g, &self.core));
            result = save_ranges(&mut self.backup, &self.g, &mut path, wpr, self.mover.region());
        }
        let result = result.and_then(|()| self.backup.seal());
        if let Err(error) = result {
            if self.backup.clear(self.g.p).is_err() { self.sleep_failed(); }
            return Err(error);
        }
        self.g.p.log(format_args!("VRAM kernel backup: {} bytes in {} us, copy engine {}, 64 KiB chunks, protected WPR excluded", self.backup.bytes(),
            self.timestamp().saturating_sub(started) / 1000, by_engine.is_ok()));
        Ok(())
    }

    pub fn poison_saved_vram_probe(&mut self) -> Result<()> {
        if !self.suspended || self.power_failed { return Err(GpuError::Gr("VRAM poison state", 0)); }
        let Bootstrap::Pmu(pmu) = &self.bootstrap else { return Err(GpuError::Acr("VRAM poison requires signed PMU", 0)); };
        self.backup.poison(&self.g, pmu.wpr_range()?)
    }

    pub fn restore_saved_vram_probe(&mut self) -> Result<()> {
        if !self.suspended || self.power_failed { return Err(GpuError::Gr("VRAM restore state", 0)); }
        let Bootstrap::Pmu(pmu) = &self.bootstrap else { return Err(GpuError::Acr("VRAM restore requires signed PMU", 0)); };
        let started = self.timestamp();
        let result = self.backup.restore(&mut self.g, &self.core, &self.mover, pmu.wpr_range()?);
        self.g.p.log(format_args!("VRAM restore took {} us", self.timestamp().saturating_sub(started) / 1000));
        if result.is_err() { self.sleep_failed(); }
        result
    }

    pub fn clear_vram_backup_probe(&mut self) -> Result<()> {
        let result = self.backup.clear(self.g.p);
        if result.is_err() { self.sleep_failed(); }
        result
    }

    /// Before DMA is disabled: freeze channels, release secure engines and save VRAM.
    pub fn prepare_cold(&mut self) -> Result<()> {
        if self.cold_prepared { return Err(GpuError::Gr("cold sleep already prepared", 0)); }
        let result = (|| {
            self.suspend()?;
            self.unload_pmu_probe()?;
            self.save_vram_probe()?;
            for (saved, ch) in self.cold_errors.iter_mut().zip(self.chans.iter()) { *saved = ch.as_ref().map_or(0, |c| c.error); }
            self.cold_prepared = true;
            self.g.p.log(format_args!("cold sleep: CPU backup sealed; secure engines unloaded, channels frozen"));
            Ok(())
        })();
        if result.is_err() { self.sleep_failed(); }
        result
    }

    /// CPU integrity and identity check, safe before enabling DMA or running devinit.
    pub fn cold_resume_check(&self) -> Result<()> {
        if !self.cold_prepared || !self.suspended || self.power_failed
            || self.g.rd(0) != self.sleep_regs[6] {
            return Err(GpuError::Gr("cold resume state", 0));
        }
        let Bootstrap::Pmu(pmu) = &self.bootstrap else { return Err(GpuError::Acr("cold resume requires signed PMU", 0)); };
        self.backup.validate(self.g.vram_size, pmu.wpr_range()?)
    }

    /// After devinit and DMA enable: restore bytes before any old GPU context is used.
    pub fn resume_cold(&mut self) -> Result<()> {
        let result = (|| {
            self.cold_resume_check()?;
            if crate::devinit::needs_post(self.g.p)
                || crate::regs::vidmem_size(self.g.rd(crate::regs::FB_MMU_LOCAL_MEMORY_RANGE)) != self.g.vram_size {
                return Err(GpuError::Gr("cold resume devinit/layout", 0));
            }
            self.restore_saved_vram_probe()?;
            self.restore_pmu_after_reset_probe()?;
            self.clear_vram_backup_probe()?;
            self.cold_prepared = false;
            self.g.p.log(format_args!("cold resume: original VRAM and channels restored; CPU backup released"));
            Ok(())
        })();
        if result.is_err() { self.sleep_failed(); }
        result
    }

    /// After a failed `resume_cold` and another power cycle: the sealed backup still holds everything, so the cold
    /// resume may run again from its check. No client ran in between.
    pub fn retry_cold(&mut self) -> Result<()> {
        if !self.cold_prepared || !self.suspended { return Err(GpuError::Gr("cold retry state", 0)); }
        let Bootstrap::Pmu(pmu) = &self.bootstrap else { return Err(GpuError::Acr("cold resume requires signed PMU", 0)); };
        self.backup.validate(self.g.vram_size, pmu.wpr_range()?)?;
        for (ch, saved) in self.chans.iter_mut().zip(self.cold_errors) { if let Some(c) = ch { c.error = saved; } }
        self.power_failed = false;
        Ok(())
    }

    /// Administrator-only injection between the actual prepare/resume phases.
    pub fn poison_cold_probe(&mut self) -> Result<()> {
        let result = (|| {
            self.cold_resume_check()?;
            self.poison_saved_vram_probe()?;
            if self.retention_probe("native-loss-expected").is_ok() {
                return Err(GpuError::Gr("VRAM loss not observed", 0));
            }
            Ok(())
        })();
        if result.is_err() { self.sleep_failed(); }
        result
    }

    /// Called with DMA disabled by the shell after a failed sleep/wake.
    pub fn sleep_failed(&mut self) {
        self.power_failed = true;
        for c in self.chans.iter_mut().flatten() { c.error = 0x4000_0000; }
    }

    pub fn enable_power_policy(&mut self) -> Result<()> {
        if !matches!(self.bootstrap, Bootstrap::Pmu(_)) {
            return Err(GpuError::Acr("power policy requires signed PMU", 0));
        }
        crate::pmu::Pmu::validate_memory_idle(self.fw)?;
        self.power = Some(crate::pmu::PowerPolicy::new());
        Ok(())
    }

    fn set_memory_idle(&mut self, idle: bool) -> Result<()> {
        let target = if idle { 405_000 } else { 3_504_000 };
        if matches!(&self.bootstrap, Bootstrap::Pmu(pmu) if pmu.memory_clock() == target) { return Ok(()); }
        let started = self.timestamp();
        self.quiesce_channels(None)?;
        if let Bootstrap::Pmu(pmu) = &mut self.bootstrap { pmu.set_memory_idle(&self.g, self.fw, idle)?; }
        self.runlist_write();
        self.g.mask(0x2630, self.runlist_bits(), 0);
        self.runlist_wait()?;
        self.g.p.log(format_args!("PMU: memory idle {idle} transition took {} us including channel quiescence", self.timestamp().saturating_sub(started) / 1000));
        Ok(())
    }

    fn update_power(&mut self, submitting: bool) -> Result<()> {
        if self.power_failed { return Err(GpuError::Acr("PMU power failure latched; cold restart required", 0)); }
        let busy = submitting || self.chans.iter().enumerate().any(|(i, c)| c.as_ref()
            .is_some_and(|c| c.error == 0 && !self.completed(chid(i)).is_ok_and(|v| v == c.seq)));
        let now = self.timestamp();
        // Busy time for utilization reporting: an interval counts as busy when work was pending at its start.
        if let Some((t, true)) = self.busy_mark { self.busy_ns = self.busy_ns.wrapping_add(now.saturating_sub(t)); }
        self.busy_mark = Some((now, busy));
        if self.power.is_none() { return Ok(()); }
        let target;
        if let Bootstrap::Pmu(pmu) = &mut self.bootstrap {
            let temp = match pmu.temperature(&self.g) {
                Ok(t) => t,
                Err(e) => {
                    // A failed sensor must not leave an otherwise responsive PMU at Boost.
                    let _ = pmu.set_core(&self.g, crate::pmu::CoreState::Idle);
                    return Err(e);
                }
            };
            target = self.power.as_mut().unwrap().target(now, busy, temp);
            if temp >= crate::pmu::OVERTEMPERATURE {
                pmu.set_core(&self.g, crate::pmu::CoreState::Idle)?;
                return Err(GpuError::Acr("PMU overtemperature shutdown", temp));
            }
        } else { return Ok(()); }
        if busy || target != crate::pmu::CoreState::Idle { self.set_memory_idle(false)?; }
        if let Bootstrap::Pmu(pmu) = &mut self.bootstrap {
            let temp = pmu.set_core(&self.g, target)?;
            self.power.as_mut().unwrap().observe_temperature(temp);
            if temp >= crate::pmu::OVERTEMPERATURE { return Err(GpuError::Acr("PMU overtemperature shutdown", temp)); }
        }
        if !busy && target == crate::pmu::CoreState::Idle && self.power.as_ref().unwrap().memory_idle(now) {
            self.set_memory_idle(true)?;
        }
        Ok(())
    }

    fn device_fault(&mut self, e: GpuError) {
        if self.power_failed || self.suspended { return; }
        self.power_failed = true;
        self.g.p.log(format_args!("device runtime failed; cold restart required; blocking submissions: {e:?}"));
        self.g.mask(0x2630, self.runlist_bits(), self.runlist_bits());
        for ch in self.chans.iter_mut().flatten() { ch.error = 0x4000_0000; }
    }

    /// Called every 100 ms even when there are no clients or interrupts.
    pub fn power_tick(&mut self) {
        if self.power_failed || self.suspended { return; }
        // Do not acknowledge PFIFO here: its MSI must wake fence waiters.
        if let Err(e) = self.poll_pmu().and_then(|()| self.update_power(false)) { self.device_fault(e); return; }
        self.check_stall();
        if let Some(cbc) = self.g.cbc { cbc.report(&self.g); }
    }

    /// Status only: callers hold the GPU lock; do not acknowledge any interrupts.
    pub fn runtime_failed(&self) -> bool { self.power_failed }

    fn poll_pmu(&mut self) -> Result<()> {
        match &mut self.bootstrap {
            Bootstrap::Pmu(pmu) => pmu.poll(&self.g),
            Bootstrap::Sec2(_) => Ok(()),
        }
    }

    // ---- address spaces

    pub fn space_new(&mut self) -> Result<u32> {
        if self.power_failed || self.suspended { return Err(GpuError::Gr("new space on offline device", 0)); }
        let i = self.spaces.iter().position(Option::is_none).ok_or(GpuError::Gr("no free space", 0))?;
        let vmm = Vmm::new(&mut self.g, false)?;
        self.spaces[i] = Some(Space { vmm });
        if let Err(e) = self.gr.map_buffers(&mut self.g, &vmm) {
            // Keep the PDB and partial page tables until cold restart after an uncertain flush.
            self.device_fault(e);
            return Err(e);
        }
        Ok(i as u32)
    }

    pub fn space_free(&mut self, s: u32) -> Result<()> {
        if self.power_failed || self.suspended { return Err(GpuError::Gr("free space on offline device", s)); }
        self.vmm(s)?;
        for i in 0..MAX_CHANNELS {
            if self.chans[i].as_ref().is_some_and(|c| c.space == s as usize) {
                self.chan_free(chid(i))?;
            }
        }
        if let Some(sp) = self.spaces.get_mut(s as usize).and_then(Option::take) {
            sp.vmm.destroy(&mut self.g);
            // Its compressed pages, if any, were not unmapped one by one.
            if self.g.cbc.is_some() { self.g.flush_l2()?; }
        }
        Ok(())
    }

    /// Called under the submission lock before removing or replacing user PTEs.
    pub fn space_idle(&mut self, s: u32) -> Result<bool> {
        if self.power_failed || self.suspended { return Err(GpuError::Gr("idle check on offline device", s)); }
        self.vmm(s)?;
        self.service();
        if self.power_failed { return Err(GpuError::Gr("idle check service failed", s)); }
        for (i, ch) in self.chans.iter().enumerate() {
            if let Some(ch) = ch.as_ref().filter(|ch| ch.space == s as usize) {
                if ch.error != 0 || self.completed(chid(i))? != ch.seq { return Ok(false); }
            }
        }
        Ok(true)
    }

    fn vmm(&self, s: u32) -> Result<Vmm> {
        self.spaces.get(s as usize).copied().flatten().map(|sp| sp.vmm).ok_or(GpuError::Gr("bad space", s))
    }

    fn check_user_va(va: u64, len: u64) -> Result<()> {
        if va < USER_VA_START || va & 0xfff != 0 || len & 0xfff != 0 || va.checked_add(len).is_none_or(|e| e > KERNEL_VA_BASE) {
            return Err(GpuError::Gr("bad va", va as u32));
        }
        Ok(())
    }

    // ---- memory

    pub fn vram_alloc(&mut self, size: u64, align: u64) -> Result<u64> {
        let align = align.max(0x1000);
        let size = size.next_multiple_of(align);
        let a = self.g.valloc_user(size, align)?;
        if let Some(cbc) = self.g.cbc && let Err(e) = cbc.clear_range(&self.g, a, size) { self.device_fault(e); return Err(e); }
        if let Err(e) = self.clear_by_engine(a, size) {
            if !self.clearer_failed { self.g.p.log(format_args!("VRAM clear: copy engine failed ({e:?}), using the CPU")); }
            self.clearer_failed = true;
            // Written before the stop would race with a clear that is only late.
            if let Some(m) = self.clearer.take() {
                if let Err(e) = m.stop(&self.g).and_then(|()| self.ce_update()) { self.device_fault(e); return Err(e); }
            }
            self.g.vzero(a, size);
        }
        Ok(a)
    }

    /// The CPU needs half a second for 32 MiB.
    fn clear_by_engine(&mut self, addr: u64, len: u64) -> Result<()> {
        if self.clearer_failed || self.suspended { return Err(GpuError::NoEngine("async CE")); }
        if self.clearer.is_none() {
            self.clearer = Some(self.mover.start(&mut self.g, &self.core)?);
            self.ce_update()?; // `start` put the clearer on the runlist alone
        }
        self.clearer.as_mut().unwrap().zero(&self.g, addr, len)
    }

    pub fn vram_free(&mut self, addr: u64, size: u64, align: u64) {
        self.g.vfree(addr, size.next_multiple_of(0x1000), align.max(0x1000))
    }

    /// Binds pages (`sys`: bus addresses of system pages; else VRAM page
    /// addresses) at `va`. Call `bind_done` after the last chunk.
    pub fn bind_pages(&mut self, s: u32, va: u64, pages: &[u64], sys: bool, kind: u8) -> Result<()> {
        Self::check_user_va(va, pages.len() as u64 * 0x1000)?;
        let vmm = self.vmm(s)?;
        vmm.map_pages(&mut self.g, va, pages, sys, kind)
    }

    pub fn bind_vram(&mut self, s: u32, va: u64, addr: u64, len: u64, kind: u8) -> Result<()> {
        Self::check_user_va(va, len)?;
        let vmm = self.vmm(s)?;
        vmm.map_vram(&mut self.g, va, addr, len, kind)
    }

    pub fn bind_done(&mut self, s: u32) -> Result<()> {
        let vmm = self.vmm(s)?;
        vmm.invalidate(&self.g)?;
        self.g.retire_compressed()
    }

    pub fn unbind(&mut self, s: u32, va: u64, len: u64) -> Result<()> {
        Self::check_user_va(va, len)?;
        let vmm = self.vmm(s)?;
        vmm.clear(&mut self.g, va, len)?;
        vmm.invalidate(&self.g)?;
        self.g.retire_compressed()
    }

    // ---- channels

    fn chan_va(i: usize) -> u64 {
        VA_CHAN_BASE + i as u64 * 0x100_0000
    }

    /// `ce`: a channel of the async copy engine instead of GR.
    pub fn chan_new(&mut self, s: u32, ce: bool) -> Result<u32> {
        if self.power_failed || self.suspended { return Err(GpuError::Gr("device unavailable", 0)); }
        let vmm = self.vmm(s)?;
        let runlist = if ce { self.ce.ok_or(GpuError::NoEngine("async CE"))?.0 } else { self.gr.runlist };
        let i = self.chans.iter().position(Option::is_none).ok_or(GpuError::Gr("no free channel", 0))?;
        let base = Self::chan_va(i);
        if u64::from(self.gr.gr_size).next_multiple_of(0x1000) > 0xc0_0000 {
            return Err(GpuError::Gr("channel context exceeds VA slot", self.gr.gr_size));
        }
        self.gr.golden.ok_or(GpuError::Gr("no golden context", 0))?;
        let ctx_len = if ce { 0x1000 } else { u64::from(self.gr.gr_size).next_multiple_of(0x1000) };
        let lengths = [0x1000, 0x1000, ctx_len];
        let mut vram = [None; 3];
        let mut dma = [None; 3];
        // Allocate everything before publishing PTEs, so OOM can release it safely.
        let allocated = (|| {
            for (slot, len) in vram.iter_mut().zip(lengths) { *slot = Some(self.g.valloc(len, 0x1000)?); }
            for (slot, len) in dma.iter_mut().zip([0x1000, FENCE_RING, GPFIFO_ENTRIES as usize * 8]) { *slot = Some(self.g.dma(len)?); }
            Ok(())
        })();
        if let Err(e) = allocated {
            for buf in dma.into_iter().flatten() {
                if !unsafe { self.g.p.dma_free(buf) } { self.g.p.log(format_args!("channel allocation: DMA free retained {:#x} bytes at {:#x}", buf.size, buf.iova)); }
            }
            for (addr, len) in vram.into_iter().zip(lengths) {
                if let Some(addr) = addr { self.g.vfree(addr, len, 0x1000); }
            }
            return Err(e);
        }
        let [inst, mmio, ctx] = vram.map(Option::unwrap);
        let [fence, kpush, gpfifo] = dma.map(Option::unwrap);
        // Record ownership before any fallible PTE update can expose these buffers.
        self.chans[i] = Some(Chan { space: s as usize, ce, inst, gpfifo, fence, kpush, put: 0, seq: 0, ctx: (mmio, ctx), error: 0 });
        let prepared = (|| {
            let g = &mut self.g;
            vmm.join(g, inst, 1 << 49);
            if !ce { self.gr.channel_ctx_into(g, &vmm, inst, base + 0x30_0000, base + 0x40_0000, mmio, ctx)?; }
            vmm.map(g, base + 0x10_0000, fence.iova, 0x1000, true)?;
            vmm.map(g, base + 0x20_0000, kpush.iova, FENCE_RING as u64, true)?;
            vmm.map(g, base, gpfifo.iova, gpfifo.size as u64, true)?;
            g.channel_setup_prepared(&self.core, chid(i), runlist, vmm, inst, base, gpfifo);
            self.runlist_update()
        })();
        if let Err(e) = prepared {
            // shortcut: partial PTE/TLB/runlist failure pins the slot and VMM until cold restart.
            self.device_fault(e);
            return Err(e);
        }
        Ok(chid(i))
    }

    fn chan_index(&self, id: u32) -> Result<usize> {
        let i = (id as usize).wrapping_sub(1);
        if i < MAX_CHANNELS && self.chans[i].is_some() { Ok(i) } else { Err(GpuError::Gr("bad channel", id)) }
    }

    pub fn chan_space(&self, id: u32) -> Option<u32> {
        let i = self.chan_index(id).ok()?;
        self.chans[i].as_ref().map(|c| c.space as u32)
    }

    pub fn chan_free(&mut self, id: u32) -> Result<()> {
        if self.power_failed || self.suspended { return Err(GpuError::Gr("free channel on offline device", id)); }
        let i = self.chan_index(id)?;
        // disable, preempt the TSG (a killed channel is already off the runlist), unbind
        self.g.mask(0x800004 + id * 8, 0x800, 0x800);
        let healthy = self.chans[i].as_ref().is_some_and(|c| c.error == 0);
        let off = self.preempt(i, if healthy { 2000 } else { 100 });
        let mut ch = self.chans[i].take().unwrap();
        if off.is_ok() {
            if let Err(e) = self.runlist_update() { self.device_fault(e); }
        }
        if !self.power_failed {
            if let Err(e) = self.retire_channel_mappings(i, ch.space as u32) { self.device_fault(e); }
        }
        if self.power_failed {
            // Keep DMA targets and page tables until a cold restart proves the engine is gone.
            ch.error = 0x4000_0000;
            self.chans[i] = Some(ch);
            return Err(GpuError::Gr("channel free could not quiesce device", id));
        }
        self.g.wr(0x800000 + id * 8, 0);
        self.g.vfree(ch.inst, 0x1000, 0x1000);
        self.g.vfree(ch.ctx.0, 0x1000, 0x1000);
        self.g.vfree(ch.ctx.1, if ch.ce { 0x1000 } else { u64::from(self.gr.gr_size).next_multiple_of(0x1000) }, 0x1000);
        for buf in [ch.fence, ch.kpush, ch.gpfifo] {
            if !unsafe { self.g.p.dma_free(buf) } { self.g.p.log(format_args!("channel {id}: DMA free retained {:#x} bytes at {:#x}", buf.size, buf.iova)); }
        }
        Ok(())
    }

    fn retire_channel_mappings(&mut self, i: usize, space: u32) -> Result<()> {
        // Other channels in this VMM must not keep transactions to the old kernel buffers.
        self.quiesce_channels(Some(space as usize))?;
        let vmm = self.vmm(space)?;
        let base = Self::chan_va(i);
        vmm.clear(&mut self.g, base, u64::from(GPFIFO_ENTRIES) * 8)?;
        vmm.clear(&mut self.g, base + 0x10_0000, 0x1000)?;
        vmm.clear(&mut self.g, base + 0x20_0000, FENCE_RING as u64)?;
        vmm.clear(&mut self.g, base + 0x30_0000, 0x1000)?;
        vmm.clear(&mut self.g, base + 0x40_0000, u64::from(self.gr.gr_size).next_multiple_of(0x1000))?;
        vmm.invalidate(&self.g)?;
        self.runlist_write();
        self.g.mask(0x2630, self.runlist_bits(), 0);
        self.runlist_wait()
    }

    /// Rewrites the runlists with every live channel (one TSG each).
    fn runlist_update(&mut self) -> Result<()> {
        self.runlist_write();
        let r = self.runlist_wait();
        // The caller holds the device lock; IRQ recovery cannot consume a pending fault.
        let recoveries = self.recoveries;
        self.service();
        if self.power_failed {
            Err(GpuError::Gr("runlist recovery failed", 0))
        } else if self.recoveries != recoveries {
            if r.is_err() { self.g.p.log(format_args!("runlist update: pending FIFO fault recovered under device lock")); }
            Ok(())
        } else {
            r
        }
    }

    fn runlist_write(&mut self) {
        let page = if self.rl_flip { 0x1000 } else { 0 };
        self.rl_flip = !self.rl_flip;
        self.runlist_submit(self.core.runlist_buf + page, self.gr.runlist, false);
        if let Some((rl, _)) = self.ce { self.runlist_submit(self.ce_buf + page, rl, true); }
    }

    fn runlist_submit(&self, buf: u64, runlist: u8, ce: bool) {
        let clearer = self.clearer.as_ref().filter(|_| ce).map(|m| (0, m.inst()));
        let users = self.chans.iter().enumerate().filter_map(|(i, c)| c.as_ref().filter(|c| c.error == 0 && c.ce == ce).map(|c| (chid(i), c.inst)));
        let mut n = 0u64;
        for (id, inst) in clearer.into_iter().chain(users) {
            let e = buf + n * 16;
            self.g.vwr(e, (1 << 26) | (128 << 18) | (3 << 14) | 0x2000 | id);
            self.g.vwr(e + 4, 0);
            self.g.vwr(e + 8, id);
            self.g.vwr(e + 12, (inst >> 12) as u32);
            n += 1;
        }
        self.g.runlist_submit(buf, runlist, (n * 2) as u32);
    }

    fn runlist_wait(&self) -> Result<()> {
        self.g.runlist_wait(self.gr.runlist)?;
        self.ce.map_or(Ok(()), |(rl, _)| self.g.runlist_wait(rl))
    }

    /// After `clearer` came or went.
    fn ce_update(&mut self) -> Result<()> {
        self.runlist_write();
        self.runlist_wait()
    }

    /// Queues user push buffers plus a fence release; returns the sequence number.
    pub fn exec(&mut self, id: u32, entries: &[(u64, u32, u32)]) -> Result<u64> {
        if self.suspended { return Err(GpuError::Gr("device suspended", 0)); }
        let i = self.chan_index(id)?;
        if let Some(e) = self.chans[i].as_ref().map(|c| c.error).filter(|&e| e != 0) {
            return Err(GpuError::Gr("channel killed by a GPU error", e));
        }
        // Complete the wake transition before publishing USERD PUT to the GPU.
        if let Err(e) = self.update_power(true) { self.device_fault(e); return Err(e); }
        let (bar1, _) = self.g.p.bar1().ok_or(GpuError::NoBar1)?;
        let base = Self::chan_va(i);
        let ch = self.chans[i].as_mut().unwrap();
        let get = unsafe {
            core::ptr::read_volatile(bar1.add((u64::from(id) * USERD_STRIDE + 0x88) as usize) as *const u32)
        };
        let used = (ch.put + GPFIFO_ENTRIES - get) % GPFIFO_ENTRIES;
        if used as usize + entries.len() + 2 >= GPFIFO_ENTRIES as usize {
            return Err(GpuError::Gr("gpfifo full", used));
        }
        ch.seq += 1;
        let seq = ch.seq;
        let slot = (seq as usize % (FENCE_RING / FENCE_SLOT)) * FENCE_SLOT;
        let fence_va = base + 0x10_0000;
        let mut w = [0u32; 8];
        let mut p = Push::new(&mut w);
        // host semaphore release, 4-byte, WFI enabled (bit 20 clear), then a non-stall
        // interrupt (PFIFO 0x2100 bit 31) so a sleeping waiter is woken
        p.mthd(0, 0x10, &[(fence_va >> 32) as u32, fence_va as u32, seq as u32, 0x0100_0002]).mthd(0, 0x20, &[0]);
        for (k, v) in p.words().iter().enumerate() {
            ch.kpush.wr32(slot + 4 * k, *v);
        }
        let n = p.len() as u32;
        let mut put = ch.put;
        let mut push = |va: u64, ndw: u32, flags: u32| {
            let o = (put % GPFIFO_ENTRIES) as usize * 8;
            ch.gpfifo.wr32(o, va as u32);
            ch.gpfifo.wr32(o + 4, ((va >> 32) as u32 & 0xff) | (ndw << 10) | if flags & 1 != 0 { 1 << 31 } else { 0 });
            put = (put + 1) % GPFIFO_ENTRIES;
        };
        for &(va, ndw, flags) in entries {
            push(va, ndw, flags);
        }
        push(base + 0x20_0000 + slot as u64, n, 0);
        ch.put = put;
        core::sync::atomic::fence(core::sync::atomic::Ordering::SeqCst);
        unsafe { core::ptr::write_volatile(bar1.add((u64::from(id) * USERD_STRIDE + 0x8c) as usize) as *mut u32, put) };
        Ok(seq)
    }

    /// Last completed sequence number (fence page is 32-bit; widened against `seq`).
    pub fn completed(&self, id: u32) -> Result<u64> {
        let i = self.chan_index(id)?;
        let ch = self.chans[i].as_ref().unwrap();
        let lo = ch.fence.rd32(0);
        let hi = ch.seq & !0xffff_ffff;
        let v = hi | u64::from(lo);
        Ok(if v > ch.seq { v - (1 << 32) } else { v })
    }

    /// Switches the GPU to MSI operation: only PFIFO (fences, faults) reaches the
    /// interrupt line; nothing else is serviced, so nothing else may assert it.
    pub fn irq_enable(&mut self) {
        self.g.wr(0x180, !PMC_IRQ_MASK);
        self.g.wr(0x160, PMC_IRQ_MASK);
        self.g.wr(0x88704, 0); // gp100_pci_msi_rearm
    }

    /// Interrupt service (gp100_mc_intr: block, handle, allow, MSI rearm).
    /// Returns PMC_INTR_0 as seen on entry.
    pub fn irq(&mut self) -> u32 {
        if self.suspended || self.power_failed { return 0; }
        let pmc = self.g.rd(0x100);
        self.g.wr(0x180, 0xffff_ffff);
        if pmc & 0x100 != 0 {
            self.service();
            if self.power_failed { return pmc; }
        }
        self.g.wr(0x160, PMC_IRQ_MASK);
        self.g.wr(0x88704, 0);
        pmc
    }

    /// Services PFIFO interrupts. A channel that caused an MMU fault or PBDMA error
    /// is disabled and taken off the runlist; its fence stops advancing and
    /// `chan_error` reports why. A GR fault also resets and re-initialises GR
    /// (`recover`), so the other channels keep running.
    pub fn service(&mut self) -> u32 {
        if self.power_failed { return 0x4000_0000; }
        if self.suspended { return 0; }
        if let Err(e) = self.poll_pmu() {
            self.device_fault(e);
            return 0x4000_0000;
        }
        let mut stat_all = 0;
        for _ in 0..4 {
            let stat = self.g.fifo_intr() & !(0x4000_0000 | 0x8000_0000);
            stat_all |= stat;
            let faults = self.g.take_faults();
            if faults.iter().all(Option::is_none) {
                break;
            }
            let (mut killed, mut reset_gr, mut reset_ce) = (false, false, false);
            for f in faults.into_iter().flatten() {
                let i = match f {
                    FifoFault::Mmu { inst, unit } => {
                        reset_gr |= unit == 0;
                        self.chans.iter().position(|c| c.as_ref().is_some_and(|c| c.inst == inst))
                    }
                    FifoFault::Pbdma(id) => (id as usize).checked_sub(1).filter(|&i| i < MAX_CHANNELS),
                    FifoFault::CtxswTimeout => {
                        reset_gr = true;
                        self.ctxsw_timeout_culprit()
                    }
                };
                let Some(i) = i else { continue };
                reset_ce |= self.is_ce(i);
                let Some(c) = self.chans[i].as_mut().filter(|c| c.error == 0) else { continue };
                c.error = stat.max(1);
                let id = chid(i);
                self.g.mask(0x800004 + id * 8, 0x800, 0x800);
                self.g.p.log(format_args!("channel {id}: killed by PFIFO error {stat:#x}"));
                killed = true;
            }
            if killed || reset_gr {
                self.recover(reset_gr, reset_ce);
                if self.power_failed { return stat_all | 0x4000_0000; }
            }
        }
        stat_all
    }

    /// gf100_fifo_intr_ctxsw_timeout: GR could not switch its context out. Find the
    /// channel GR is on, then make the hardware abandon the switch (`release_gr`);
    /// the channel from the engine status is the one to kill.
    fn ctxsw_timeout_culprit(&mut self) -> Option<usize> {
        let e = self.gr.engine_id;
        let id = self.g.engine_chid(e);
        self.g.p.log(format_args!("GR context-switch timeout on channel {id:?} (engine status {:#x})", self.g.rd(0x2640 + e * 8)));
        self.release_gr();
        id.and_then(|id| (id as usize).checked_sub(1)).filter(|&i| i < MAX_CHANNELS)
    }

    /// Makes GR abandon the context it is on by triggering an MMU fault, and consumes that fault.
    fn release_gr(&mut self) {
        let e = self.gr.engine_id;
        self.g.wr(0x2a30 + e * 4, 0x100); // trigger, MMU fault engine id 0 = GR
        let g = &self.g;
        if crate::gpu::wait(g.p, "triggered GR fault", 200, || g.rd(0x2100) & 0x1000_0000 != 0).is_err() {
            g.p.log(format_args!("GR: triggered MMU fault did not arrive"));
        }
        self.g.mask(0x2a30 + e * 4, 0x100, 0);
        self.g.fifo_intr();
        let _ = self.g.take_faults();
    }

    /// nvkm_runl_rc for both runlists: block them, reset the engine that faulted, resubmit the
    /// runlists without the killed channels, clear the runlist faults and unblock.
    fn recover(&mut self, reset_gr: bool, reset_ce: bool) {
        let bit = self.runlist_bits();
        self.g.mask(0x2630, bit, bit);
        if reset_gr {
            let result = match &mut self.bootstrap {
                Bootstrap::Sec2(sec2) => self.gr.init(&mut self.g, sec2, self.fw),
                Bootstrap::Pmu(pmu) => {
                    self.g.mask(0x200, 0x1000, 0);
                    self.g.rd(0x200);
                    self.g.p.sleep_ms(50);
                    self.g.mask(0x200, 0x1000, 0x1000);
                    self.g.rd(0x200);
                    pmu.bootstrap(&self.g).and_then(|()| self.gr.init_prepared(&mut self.g, self.fw))
                }
            };
            match result {
                Ok(()) => self.g.p.log(format_args!("GR: reset and re-initialised after a fault")),
                Err(e) => {
                    self.g.p.log(format_args!("GR: reset after a fault FAILED: {e:?}"));
                    self.device_fault(e);
                    return;
                }
            }
        }
        if let Some((_, Some(b))) = self.ce.filter(|_| reset_ce) {
            self.g.mc_reset(1 << b);
            self.g.p.log(format_args!("copy engine: reset after a fault"));
        }
        // with the fault cleared and the engine reset, the killed TSGs can be preempted off their PBDMA
        for i in 0..MAX_CHANNELS {
            if self.chans[i].as_ref().is_some_and(|c| c.error != 0) {
                let id = chid(i);
                self.g.wr(0x2634, 0x0100_0000 | id);
                if let Err(e) = crate::gpu::wait(self.g.p, "preempt", 100, || self.g.rd(0x2634) & 0x0010_0000 == 0) {
                    self.g.p.log(format_args!("channel {id}: preempt after recovery timed out"));
                    self.device_fault(e);
                    return;
                }
            }
        }
        self.runlist_write();
        self.g.wr(0x262c, bit);
        self.g.mask(0x2630, bit, 0);
        let r = self.runlist_wait();
        self.g.fifo_intr();
        self.recoveries += 1;
        self.g.p.log(format_args!("recovery #{}: runlist {} ({:?})", self.recoveries, if r.is_ok() { "resumed" } else { "STUCK" }, r.err()));
        if let Err(e) = r { self.device_fault(e); }
    }

    /// Nonzero once the channel has been killed by a GPU error.
    pub fn chan_error(&self, id: u32) -> u32 {
        self.chan_index(id).ok().and_then(|i| self.chans[i].as_ref()).map_or(0, |c| c.error)
    }

    /// (accumulated busy ns, GPU timer at the last sample); utilization is the ratio of their deltas.
    pub fn busy_time(&self) -> (u64, u64) { (self.busy_ns, self.busy_mark.map_or(0, |(t, _)| t)) }

    pub fn timestamp(&self) -> u64 {
        crate::probe::read_timer(self.g.p)
    }
}
