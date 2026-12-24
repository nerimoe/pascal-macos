//! Trace-matched NVIDIA 580 GP108 PMU startup and runtime.

use crate::falcon::{Falcon, PMU_BASE};
use crate::fw::Firmware;
use crate::gpu::{wait, Gpu, GpuError, Result, Vmm};
use crate::platform::Platform;

const SURFACE_SIZE: u64 = 0x207a00;
const SURFACE_VA: u64 = 0x0400_3000;
const MSG_OFFSET: u64 = 0x10200;
// Successful byte dumps are expensive on a synchronous VM serial console.
const TRACE: bool = cfg!(feature = "pmu-trace");

fn checksum_ok(m: &[u8]) -> bool {
    m.len() % 2 == 0 && m.chunks_exact(2)
        .fold(0u16, |s, w| s.wrapping_add(u16::from_le_bytes([w[0], w[1]]))) == 0
}

fn args() -> [u8; 48] {
    let mut b = [0; 48];
    // PMU timer input and a virtual DMA-index-1 surface descriptor.
    for (off, v) in [(0, 540_000_000u32), (0x1c, SURFACE_VA as u32),
        (0x20, (SURFACE_VA >> 32) as u32), (0x24, (1 << 29) | SURFACE_SIZE as u32)] {
        b[off..off + 4].copy_from_slice(&v.to_le_bytes());
    }
    b
}

fn valid_init(m: &[u8; 64]) -> bool {
    // shortcut: 580 GP108 ABI only; re-derive layouts before accepting another firmware.
    m[0] == 0x0f && m[1] == 0x3c && m[2] == 0 && m[3] == 0
        && m[4] == 0 && m[5] == 0x0f && m[6] == 0
        && m[12] == 0 && m[13] == 0
        && checksum_ok(&m[..0x3c])
}

/// Persistent signed PMU session; its VRAM mapping remains owned by the device.
pub struct Pmu { surface: u64, seq: u16, last_report: u64, state: CoreState, memory_clock: u32,
    inst: u64, acr: Option<crate::acr::AcrResult> }

impl Pmu {
    pub(crate) fn wpr_range(&self) -> Result<(u64, u64)> {
        let acr = self.acr.ok_or(GpuError::Acr("PMU missing WPR", 0))?;
        Ok((acr.wpr_start, acr.wpr_end))
    }
}

/// Trace-derived operating points, independent of the memory clock.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CoreState { Idle, Nominal, Boost }

impl CoreState {
    fn at_temperature(self, temp: u32) -> Self {
        if temp >= 80 { Self::Idle }
        else if temp >= 70 && self == Self::Boost { Self::Nominal }
        else { self }
    }
    fn clocks(self) -> [u32; 3] {
        match self {
            Self::Idle => [278_000, 1_088_000, 1_088_000],
            Self::Nominal => [3_037_000, 2_986_000, 2_733_000],
            Self::Boost => [3_493_000, 3_417_000, 3_138_000],
        }
    }
    fn voltage(self) -> (u32, u32) {
        match self {
            Self::Idle => (675_000, 675_000),
            Self::Nominal => (931_250, 787_500),
            Self::Boost => (1_093_750, 787_500),
        }
    }
}

/// GPU timer units are nanoseconds. Keep hysteresis independent of host polling rate.
pub struct PowerPolicy { last_busy: Option<u64>, busy_since: Option<u64>, limited: bool, boosted: bool }

const CORE_IDLE_NS: u64 = 500_000_000;
const MEMORY_IDLE_NS: u64 = 5_000_000_000;

impl PowerPolicy {
    pub fn new() -> Self { Self { last_busy: None, busy_since: None, limited: false, boosted: false } }

    pub fn observe_temperature(&mut self, temp: u32) {
        if temp >= 70 { self.limited = true; }
        else if temp <= 65 { self.limited = false; }
        if self.limited { self.boosted = false; }
    }

    pub fn target(&mut self, now: u64, busy: bool, temp: u32) -> CoreState {
        self.observe_temperature(temp);
        if !busy && self.last_busy.is_none_or(|last| now.saturating_sub(last) >= CORE_IDLE_NS) {
            self.busy_since = None;
            self.boosted = false;
            return CoreState::Idle;
        }
        if busy {
            self.last_busy = Some(now);
            let since = *self.busy_since.get_or_insert(now);
            self.boosted = now.saturating_sub(since) >= 100_000_000;
        }
        if self.limited { self.boosted = false; }
        if temp >= 80 { CoreState::Idle }
        else if self.boosted { CoreState::Boost }
        else { CoreState::Nominal }
    }

    /// Avoid GDDR5 retraining between short bursts; thermal limiting takes priority.
    pub fn memory_idle(&self, now: u64) -> bool {
        self.limited || self.last_busy.is_none_or(|last| now.saturating_sub(last) >= MEMORY_IDLE_NS)
    }
}

impl Pmu {
    pub fn temperature<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>) -> Result<u32> { temperature(g) }
    fn next_seq(&mut self) -> u16 {
        let seq = self.seq;
        self.seq = (seq + 1) % 64;
        seq
    }

    /// Return the fresh sample used to cap this transition, including a no-op.
    pub fn set_core<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, state: CoreState) -> Result<u32> {
        let started = crate::probe::read_timer(g.p);
        let sample = temperature(g);
        // Try Idle even if the fresh sensor failed; report its error after the attempt.
        let temp = sample.unwrap_or(125);
        if let Err(e) = sample { g.p.log(format_args!("PMU: sensor failed; attempting Idle: {e:?}")); }
        // Memory wake can cross a thermal limit after the policy's first sample.
        let state = state.at_temperature(temp);
        if state != CoreState::Idle && self.memory_clock != MemoryPhase::High.clock() {
            return Err(GpuError::Acr("PMU core wake requires high memory clock", self.memory_clock));
        }
        if state == self.state { return sample; }
        let f = Falcon::new(g.p, PMU_BASE);
        // Native requests 103..110: pause FLL control, validate V/F, set clocks,
        // apply voltage, resume control, then notify PERF of the completed state.
        let seq = self.next_seq();
        let mut c = frequency_control_request(seq);
        c[40] = 0;
        send_rpc(g, &f, self.surface, &c, seq, 0)?;
        for check in [true, false] {
            let seq = self.next_seq();
            c = state_voltage_request(seq, check, state);
            send_rpc(g, &f, self.surface, &c, seq, 0)?;
            if check {
                let seq = self.next_seq();
                c = state_clock_request(seq, state);
                send_rpc(g, &f, self.surface, &c, seq, 0)?;
            }
        }
        let seq = self.next_seq();
        c = frequency_control_request(seq);
        send_rpc(g, &f, self.surface, &c, seq, 0)?;
        let seq = self.next_seq();
        c = perf_notify_request(seq);
        let clocks = state.clocks();
        for (o, v) in [(36, 3u32), (40, clocks[0]), (52, clocks[1]), (64, self.memory_clock),
            (76, clocks[2]), (88, 1_296_000), (124, 1_080_000), (136, 3)] {
            c[o..o + 4].copy_from_slice(&v.to_le_bytes());
        }
        send_rpc(g, &f, self.surface, &c, seq, 0)?;
        self.state = state;
        let measured = hardware_clock(g)?;
        g.p.log(format_args!("PMU: measured core state {state:?}, GPC2 {measured} kHz"));
        g.p.log(format_args!("PMU: core state {state:?}, target GPC2 {} kHz, voltage {} uV, temperature {temp} C, transition {} us", clocks[0], state.voltage().0, crate::probe::read_timer(g.p).saturating_sub(started) / 1000));
        sample
    }

    pub fn memory_clock(&self) -> u32 { self.memory_clock }

    pub fn validate_memory_idle(fw: &dyn Firmware) -> Result<()> {
        for phase in [MemoryPhase::Runtime2505, MemoryPhase::Runtime810, MemoryPhase::RuntimeLow] {
            memory_script(fw, phase)?;
        }
        for i in 5..MEMORY_CPU.len() { memory_cpu_data(fw, i)?; }
        Ok(())
    }

    /// Caller must block scheduling and preempt every healthy channel first.
    pub fn set_memory_idle<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, fw: &dyn Firmware, idle: bool) -> Result<()> {
        let target = if idle { MemoryPhase::RuntimeLow } else { MemoryPhase::High };
        if self.memory_clock == target.clock() { return Ok(()); }
        if self.state != CoreState::Idle { return Err(GpuError::Acr("PMU memory transition requires idle core", self.memory_clock)); }
        if idle {
            for phase in [MemoryPhase::Runtime2505, MemoryPhase::Runtime810, MemoryPhase::RuntimeLow] {
                self.memory_step(g, fw, phase)?;
            }
        } else { self.memory_step(g, fw, target)?; }
        g.p.log(format_args!("PMU: memory idle {idle}, target {} kHz verified", target.clock()));
        Ok(())
    }

    fn memory_step<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, fw: &dyn Firmware, phase: MemoryPhase) -> Result<()> {
        let f = Falcon::new(g.p, PMU_BASE);
        let seq = self.next_seq();
        let mut c = frequency_control_request(seq);
        c[40] = 0;
        send_rpc(g, &f, self.surface, &c, seq, 0)?;
        let seq = self.next_seq();
        memory_transition(g, &f, self.surface, fw, phase, seq)?;
        let seq = self.next_seq();
        c = perf_notify_request(seq);
        let clocks = self.state.clocks();
        for (o, v) in [(36, 3u32), (40, clocks[0]), (52, clocks[1]),
            (64, phase.clock()), (76, clocks[2]),
            (88, 1_296_000), (124, 1_080_000), (136, 3)] {
            c[o..o + 4].copy_from_slice(&v.to_le_bytes());
        }
        send_rpc(g, &f, self.surface, &c, seq, 0)?;
        let seq = self.next_seq();
        send_rpc(g, &f, self.surface, &frequency_control_request(seq), seq, 0)?;
        self.memory_clock = phase.clock();
        Ok(())
    }
    pub fn start<P: Platform + ?Sized>(g: &mut Gpu<'_, P>, fwr: &dyn Firmware) -> Result<(Self, crate::gr::Gr)> {
        for phase in [MemoryPhase::BootLow, MemoryPhase::High] { memory_script(fwr, phase)?; }
        // Validate runtime-low data separately when enabling the idle policy.
        for i in 0..5 { memory_cpu_data(fwr, i)?; }
        let objects = fwr.need("pmu/object-setup.bin")?;
        if !valid_objects(objects) { return Err(GpuError::Acr("PMU object bundle layout", objects.len() as u32)); }
        let p = g.p;
        let f = Falcon::new(p, PMU_BASE);
        f.reset(p)?;
        let surface = g.valloc(SURFACE_SIZE.next_multiple_of(0x1000), 0x1000)?;
        let vmm = Vmm::new(g, false)?;
        let inst = g.valloc(0x1000, 0x1000)?;
        vmm.map(g, SURFACE_VA, surface, SURFACE_SIZE.next_multiple_of(0x1000), false)?;
        vmm.join(g, inst, 1 << 40);
        // GR reset this soon after devinit leaves every GR register at 0xbad00100. 370 ms after devinit works, 190 ms does not.
        p.sleep_ms(250);
        g.mask(0x200, 0x1000, 0);
        g.rd(0x200);
        p.sleep_ms(50);
        g.mask(0x200, 0x1000, 0x1000);
        g.rd(0x200);
        let acr = crate::acr::acr_prepare_pmu(g, fwr)?;
        let started = start_surface(g, surface, inst).and_then(|()| {
            setup_objects(g, &f, surface, objects)?;
            send_rpc(g, &f, surface, &acr_request(30, None), 30, 0)?;
            send_rpc(g, &f, surface, &acr_request(31, Some(2)), 31, 0)?;
            send_rpc(g, &f, surface, &acr_request(32, Some(3)), 32, 0)?;
            let mut gr = crate::gr::Gr::oneinit(g)?;
            gr.init_prepared(g, fwr)?;
            reclock(g, &f, surface, fwr)?;
            Ok(gr)
        });
        let gr = match started {
            Ok(gr) => gr,
            Err(e) => { f.reset(p)?; return Err(e); }
        };
        p.log(format_args!("PMU: runtime active at high core/memory clocks"));
        Ok((Self { surface, seq: 1, last_report: crate::probe::read_timer(p), state: CoreState::Nominal,
            memory_clock: MemoryPhase::High.clock(), inst, acr: Some(acr) }, gr))
    }

    pub fn bootstrap<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>) -> Result<()> {
        let f = Falcon::new(g.p, PMU_BASE);
        for id in [2, 3] {
            let seq = self.next_seq();
            send_rpc(g, &f, self.surface, &acr_request(seq, Some(id)), seq, 0)?;
        }
        Ok(())
    }

    /// Points the L2 at the compression line storage; the register takes writes from signed firmware only.
    pub(crate) fn write_cbc_base<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, base: u32) -> Result<()> {
        let seq = self.next_seq();
        send_rpc(g, &Falcon::new(g.p, PMU_BASE), self.surface, &cbc_request(seq, base), seq, 0)
    }

    /// Caller must drain/preempt channels and keep scheduling blocked afterward.
    pub(crate) fn unload<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>) -> Result<()> {
        if self.state != CoreState::Idle || self.memory_clock != MemoryPhase::RuntimeLow.clock() {
            return Err(GpuError::Acr("PMU unload requires idle clocks", self.memory_clock));
        }
        let seq = self.next_seq();
        send_rpc(g, &Falcon::new(g.p, PMU_BASE), self.surface, &unload_request(seq), seq, 0)?;
        g.p.log(format_args!("PMU: native unload RPC completed"));
        Ok(())
    }

    /// Scheduling remains blocked; successful signed unload precedes this call.
    pub(crate) fn restart<P: Platform + ?Sized>(&mut self, g: &mut Gpu<'_, P>, fw: &dyn Firmware, gr: &mut crate::gr::Gr) -> Result<()> {
        let previous = self.acr.ok_or(GpuError::Acr("PMU missing restart storage", 0))?;
        let objects = fw.need("pmu/object-setup.bin")?;
        if !valid_objects(objects) { return Err(GpuError::Acr("PMU object bundle layout", objects.len() as u32)); }
        g.vzero(self.surface, SURFACE_SIZE.next_multiple_of(0x1000));
        let f = Falcon::new(g.p, PMU_BASE);
        f.reset(g.p)?;
        // As in `start`: a cold resume gets here about 100 ms after devinit, too early for the GR reset.
        g.p.sleep_ms(250);
        g.mask(0x200, 0x1000, 0);
        g.rd(0x200);
        g.p.sleep_ms(50);
        g.mask(0x200, 0x1000, 0x1000);
        g.rd(0x200);
        self.acr = Some(crate::acr::acr_prepare_pmu_reuse(g, fw, &previous)?);
        start_surface(g, self.surface, self.inst)?;
        setup_objects(g, &f, self.surface, objects)?;
        send_rpc(g, &f, self.surface, &acr_request(30, None), 30, 0)?;
        self.seq = 31;
        self.bootstrap(g)?;
        let context_size = gr.gr_size;
        let started = gr.init_prepared(g, fw);
        // The channels' contexts keep the old size; a failed attempt must not change it for the next one.
        let size = core::mem::replace(&mut gr.gr_size, context_size);
        started?;
        if context_size != size { return Err(GpuError::Gr("restart context size changed", size)); }
        reclock(g, &f, self.surface, fw)?;
        self.seq = 1;
        self.last_report = crate::probe::read_timer(g.p);
        self.state = CoreState::Nominal;
        self.memory_clock = MemoryPhase::High.clock();
        Ok(())
    }

    pub(crate) fn secure_unload<P: Platform + ?Sized>(&mut self, g: &mut Gpu<'_, P>, fw: &dyn Firmware) -> Result<()> {
        let previous = self.acr.ok_or(GpuError::Acr("PMU missing restart storage", 0))?;
        self.unload(g)?;
        crate::acr::acr_unload_reuse(g, fw, &previous)
    }

    pub fn poll<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>) -> Result<()> {
        let f = Falcon::new(g.p, PMU_BASE);
        if f.rd(0x100) & 0x10 != 0 { return Err(GpuError::Acr("PMU runtime halted", f.rd(0x100))); }
        let now = crate::probe::read_timer(g.p);
        if now.wrapping_sub(self.last_report) >= 30_000_000_000 {
            self.last_report = now;
            let temp = g.rd(0x20460);
            g.p.log(format_args!("PMU: runtime temperature {} C, sensor valid {}", (temp & 0x1fff8) >> 8, temp & 0x2000_0000 != 0));
            hardware_clock(g)?;
            measure_clock(g, true)?;
        }
        for _ in 0..16 {
            if f.rd(0x4c8) == f.rd(0x4cc) { return Ok(()); }
            drain_notification(g, &f, self.surface)?;
        }
        Err(GpuError::Acr("PMU runtime notification overflow", f.rd(0x4c8)))
    }
}

const OBJECTS: [(u8, u8); 20] = [(0x13, 0x1c), (0x13, 0x1b), (0x13, 0x19), (0x13, 0x1a),
    (0x18, 0x26), (0x18, 0x27), (0x18, 0x28), (0x18, 0x29),
    (0x0e, 0x13), (0x0e, 0x12), (0x0e, 0x14),
    (0x14, 0x22), (0x14, 0x23), (0x14, 0x24),
    (0x0d, 1), (0x0d, 2), (0x0d, 3), (0x0d, 4), (0x0d, 5), (0x0d, 6)];

// Exact non-transition LOAD/control payloads from the pinned GP108 trace.
const LOADS: [(u8, u8, &[u8]); 9] = [
    (0x0e, 3, &[]), (0x0e, 4, &[0; 8]),
    (0x14, 6, &[0; 12]), (0x14, 3, &[0x6f, 0x18, 4, 0]),
    (0x14, 10, &[1, 0, 0, 0]), (0x14, 4, &[1, 0, 0, 0]),
    (0x0d, 10, &[2, 0, 0, 0, 0x18, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
    (0x0d, 10, &[4, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
    (0x13, 2, &[1, 0, 0, 0])];

fn load_request(i: usize) -> [u8; 236] {
    let (unit, function, body) = LOADS[i];
    let mut c = first_request(false);
    let seq = OBJECTS.len() + i + 1;
    c[0] = (seq.wrapping_sub(1) % 16) as u8;
    c[4..6].copy_from_slice(&(36u16 + body.len() as u16).to_le_bytes());
    c[8] = unit; c[11] = seq as u8; c[21] = unit; c[22] = function;
    c[36..36 + body.len()].copy_from_slice(body);
    c
}

fn valid_objects(b: &[u8]) -> bool {
    let n = SURFACE_SIZE as usize;
    b.len() == n + OBJECTS.len() * 2048 && b[..0x10600].iter().all(|&v| v == 0)
        && b[n..].chunks_exact(2048).zip(OBJECTS).all(|(c, (unit, class))| {
            let size = u16::from_le_bytes([c[4], c[5]]);
            (36..=2048).contains(&size) && c[6..8] == [0, 0] && c[8..11] == [unit, 12, 1]
                && c[12..20] == [0, 0, 0, 0, 20, 0, 0, 0]
                && c[20..28] == [0, unit, 0, 0, 0x1b, 0, 0, 0] && c[36..40] == [class, 0, 0, 0]
        })
}

fn first_request(config: bool) -> [u8; 236] {
    let mut b = [0; 236];
    b[4..6].copy_from_slice(&(if config { 0x448u16 } else { 0x24u16 }).to_le_bytes());
    b[8..12].copy_from_slice(&[0x13, 12, 1, 1]);
    b[16..20].copy_from_slice(&20u32.to_le_bytes());
    // Dispatcher 0x2685f selects size 0x10; 0x26927 returns status 1 without a handler call.
    b[20..28].copy_from_slice(&[0, 0x13, if config { 0 } else { 0x10 }, 0, 0x1b, 0, 0, 0]);
    if config { b[36] = 0x1c; }
    b
}

fn valid_reply(m: &[u8; 64], rpc: &[u8; 16], c: &[u8], seq: u16, status: u8) -> bool {
    // Reply flags identify the servicing PMU task in the pinned 580 trace.
    let flags = match c[21] { 0x0f => 1, 2 => 6, 0x18 => 9, 0x14 | 8 => 12, 0x0a => 14, _ => 16 };
    m[..12] == [0x0f, 24, 0, 0, 0, 0x0f, 4, 0, 0, 0, 20, 0]
        && m[12..14] == seq.to_le_bytes() && m[20] == c[11] && m[21] <= 3 && m[22..24] == [0, 0]
        && checksum_ok(&m[..24])
        && rpc[..8] == [c[20], c[21], c[22], 0, flags, status, 0, 0]
}

// Only the two PERF notification layouts observed in this driver's trace are accepted.
fn valid_notification(m: &[u8; 64]) -> bool {
    let size = usize::from(m[1]);
    m[0] == 0x13 && m[2..6] == [0, 0, 0, 0x13]
        && matches!((size, m[6]), (48, 0) | (20, 1))
        && u16::from_le_bytes([m[10], m[11]]) == (size - 4) as u16
        && checksum_ok(&m[..size])
}

fn drain_notification<P: Platform + ?Sized>(g: &Gpu<'_, P>, f: &Falcon<'_, P>, surface: u64) -> Result<()> {
    let tail = f.rd(0x4cc);
    let head = f.rd(0x4c8);
    if head >= 16 || tail >= 16 || head == tail { return Err(GpuError::Acr("PMU notification queue", head)); }
    let mut m = [0; 64];
    let mut prev = [0; 16];
    g.vread(surface + MSG_OFFSET + u64::from(tail) * 64, &mut m);
    g.vread(surface + MSG_OFFSET + u64::from((tail + 15) % 16) * 64, &mut prev);
    let valid = valid_notification(&m) && u16::from_le_bytes([m[12], m[13]]) == u16::from_le_bytes([prev[12], prev[13]]).wrapping_add(1);
    if TRACE || !valid { g.p.log(format_args!("PMU: unsolicited message {:02x?}", m)); }
    if !valid {
        return Err(GpuError::Acr("PMU unknown notification", u32::from(m[0])));
    }
    f.wr(0x4cc, (tail + 1) % 16);
    f.wr(0x004, 0x40);
    Ok(())
}

fn send_rpc<P: Platform + ?Sized>(g: &Gpu<'_, P>, f: &Falcon<'_, P>, surface: u64,
    c: &[u8], seq: u16, status: u8) -> Result<()> {
    // SEQ runs on HPQ; keep the existing independent LPQ slot numbering.
    let (head, queue_tail, base) = if matches!(c[21], 2 | 0x0f) { (0x4a0, 0x4b0, 0x200) } else { (0x4a4, 0x4b4, 0x8200) };
    if !(36..=2048).contains(&c.len()) || !(36..=2048).contains(&usize::from(u16::from_le_bytes([c[4], c[5]]))) {
        return Err(GpuError::Acr("PMU request bounds", c.len() as u32));
    }
    let slot = f.rd(head);
    for _ in 0..16 {
        if f.rd(0x4c8) == f.rd(0x4cc) { break; }
        drain_notification(g, f, surface)?;
    }
    let mut tail = f.rd(0x4cc);
    if slot >= 16 || tail >= 16 || f.rd(head) != slot || f.rd(queue_tail) != slot || f.rd(0x4c8) != tail {
        return Err(GpuError::Acr("PMU RPC queue not empty", f.rd(head)));
    }
    let off = base + u64::from(slot) * 2048;
    // Keep 2 KiB queue slots zero-padded without putting them on the kernel stack.
    g.vzero(surface + off, 2048);
    g.vwrite(surface + off, c);
    g.vwr(surface + off, (u32::from_le_bytes(c[..4].try_into().unwrap()) & !0xff) | slot);
    // Flush posted VRAM writes before publishing the queue head, as in RM's trace.
    g.wr(0x70000, 1);
    wait(g.p, "PMU RPC BAR flush", 100, || g.rd(0x70000) & 2 == 0)?;
    f.wr(head, (slot + 1) % 16);
    let mut ready = Ok(());
    for _ in 0..16 {
        ready = wait(g.p, "PMU RPC completion", 1000, || f.rd(0x4c8) != f.rd(0x4cc));
        if ready.is_err() { break; }
        let mut m = [0; 64];
        tail = f.rd(0x4cc);
        if tail >= 16 || f.rd(0x4c8) >= 16 { return Err(GpuError::Acr("PMU reply queue bounds", tail)); }
        g.vread(surface + MSG_OFFSET + u64::from(tail) * 64, &mut m);
        if m[0] == 0x0f { break; }
        drain_notification(g, f, surface)?;
    }
    if ready.is_err() {
        let mut pcs = [0; 16];
        let total = (f.rd(0x148) >> 16) & 0xff;
        let n = (total as usize).min(pcs.len());
        for (i, pc) in pcs[..n].iter_mut().enumerate() {
            f.wr(0x148, total - n as u32 + i as u32);
            *pc = f.rd(0x14c);
        }
        g.p.log(format_args!("PMU: RPC timeout cpuctl {:#x} irq {:#x}; PC {:x?}", f.rd(0x100), f.rd(0x008), &pcs[..n]));
        if f.rd(0x100) & 0x10 != 0 {
            let mut regs = [0; 32];
            for (i, v) in regs.iter_mut().enumerate() {
                f.wr(0x200, (i as u32) << 8 | 8);
                g.p.sleep_ms(1);
                *v = f.rd(0x20c);
                g.p.log(format_args!("PMU: halted reg {i} = {v:#x}, debug cmd {:#x}", f.rd(0x200)));
            }
            let sp = regs[20];
            if sp & 3 == 0 && sp <= 0xff00 {
                let mut stack = [0; 64];
                for (i, v) in stack.iter_mut().enumerate() { *v = f.read_dmem32(sp + i as u32 * 4); }
                g.p.log(format_args!("PMU: halted stack at {sp:#x}: {stack:x?}"));
            }
        }
    }
    let mut m = [0; 64];
    let mut rpc = [0; 16];
    g.vread(surface + MSG_OFFSET + u64::from(tail) * 64, &mut m);
    g.vread(surface + off + 20, &mut rpc);
    let fault = g.rd(0x259c);
    let errors = (f.rd(0x168), f.rd(0x16c));
    let log_reply = || {
        g.p.log(format_args!("PMU: RPC message {:02x?}; returned header {:02x?}", m, rpc));
        g.p.log(format_args!("PMU: RPC command head/tail {:#x}/{:#x} MSG head/tail {:#x}/{:#x}, PFIFO fault {fault:#x}, falcon-exterr {:#x}/{:#x}",
            f.rd(head), f.rd(queue_tail), f.rd(0x4c8), f.rd(0x4cc), errors.0, errors.1));
    };
    if ready.is_err() { log_reply(); }
    ready?;
    let mut prev = [0; 16];
    g.vread(surface + MSG_OFFSET + u64::from((tail + 15) % 16) * 64, &mut prev);
    let message_seq = u16::from_le_bytes([prev[12], prev[13]]).wrapping_add(1);
    if f.rd(0x4c8) >= 16 || f.rd(0x4c8) == tail || f.rd(0x4cc) != tail
        || f.rd(queue_tail) != (slot + 1) % 16 || !valid_reply(&m, &rpc, c, message_seq, status)
        || fault != 0 || errors != (0, 0) {
        log_reply();
        // A well-formed refusal leaves the session usable: take it off the queue.
        if f.rd(0x4cc) == tail && f.rd(0x4c8) == (tail + 1) % 16 && f.rd(queue_tail) == (slot + 1) % 16
            && valid_reply(&m, &rpc, c, message_seq, rpc[5]) && fault == 0 && errors == (0, 0) {
            f.wr(0x4cc, (tail + 1) % 16);
            f.wr(0x004, 0x40);
            return Err(GpuError::Acr("PMU RPC refused", u32::from(rpc[5])));
        }
        return Err(GpuError::Acr("PMU RPC invalid reply", u32::from(rpc[5])));
    }
    if TRACE { log_reply(); }
    f.wr(0x4cc, (tail + 1) % 16);
    f.wr(0x004, 0x40);
    if TRACE {
        g.p.log(format_args!("PMU: RPC seq {seq} unit {:#x} function {:#x} class {:#x} returned status {status}, checksum OK", c[21], c[22], c[36]));
    }
    Ok(())
}

fn setup_objects<P: Platform + ?Sized>(g: &Gpu<'_, P>, f: &Falcon<'_, P>, surface: u64, b: &[u8]) -> Result<()> {
    if f.rd(0x4c8) != 1 || f.rd(0x4cc) != 0 { return Err(GpuError::Acr("PMU init queue", f.rd(0x4c8))); }
    f.wr(0x4cc, 1);
    f.wr(0x004, 0x40);
    g.vwrite(surface + 0x10600, &b[0x10600..SURFACE_SIZE as usize]);
    for (i, raw) in b[SURFACE_SIZE as usize..].chunks_exact(2048).enumerate() {
        let mut c = [0; 2048];
        c.copy_from_slice(raw);
        c[0] = (i % 16) as u8;
        c[11] = (i + 1) as u8;
        send_rpc(g, f, surface, &c, (i + 1) as u16, 0)?;
    }
    g.p.log(format_args!("PMU: 20 board-object configurations accepted"));
    for i in 0..LOADS.len() {
        send_rpc(g, f, surface, &load_request(i), (OBJECTS.len() + i + 1) as u16, 0)?;
    }
    Ok(())
}

fn read_clocks<P: Platform + ?Sized>(g: &Gpu<'_, P>, f: &Falcon<'_, P>, surface: u64, seq: u16) -> Result<u32> {
    // CLK RPC 9 returns the periodic hardware-counter sample, not a requested target.
    g.p.sleep_ms(1250);
    let mut c = first_request(false);
    c[0] = (seq.wrapping_sub(1) % 16) as u8; c[4..6].copy_from_slice(&168u16.to_le_bytes());
    c[8] = 0x0d; c[11] = seq as u8; c[21] = 0x0d; c[22] = 9;
    c[36..40].copy_from_slice(&0x1000u32.to_le_bytes());
    send_rpc(g, f, surface, &c, seq, 0)?;
    let mut reply = [0; 148];
    g.vread(surface + 0x8200 + u64::from((f.rd(0x4b4) + 15) % 16) * 2048 + 20, &mut reply);
    let mut values = [0; 32];
    for (v, raw) in values.iter_mut().zip(reply[20..].chunks_exact(4)) {
        *v = u32::from_le_bytes(raw.try_into().unwrap());
    }
    g.p.log(format_args!("PMU: CLK counter sample mask {:#x}, kHz by API bit {:?}",
        u32::from_le_bytes(reply[16..20].try_into().unwrap()), values));
    if values[12] == 0 { return Err(GpuError::Acr("PMU clock counter sample empty", 0)); }
    Ok(values[12])
}

fn transition_request(unit: u8, function: u8, seq: u16) -> [u8; 236] {
    let mut c = first_request(false);
    c[0] = (seq.wrapping_sub(1) % 16) as u8;
    c[4..6].copy_from_slice(&236u16.to_le_bytes());
    c[8] = unit; c[11] = seq as u8; c[21] = unit; c[22] = function;
    c
}

fn unload_request(seq: u16) -> [u8; 40] {
    let mut c = transition_request(0x0f, 1, seq);
    c[4..6].copy_from_slice(&40u16.to_le_bytes());
    c[..40].try_into().unwrap()
}

fn voltage_request(seq: u16, check: bool, high: bool) -> [u8; 236] {
    state_voltage_request(seq, check, if high { CoreState::Nominal } else { CoreState::Idle })
}

fn state_voltage_request(seq: u16, check: bool, state: CoreState) -> [u8; 236] {
    let mut c = transition_request(0x0e, if check { 5 } else { 2 }, seq);
    let (uv, noise_uv) = state.voltage();
    for (off, value) in [(0x10, 1u32), (0x14, 1), (0x1c, uv), (0x20, noise_uv)] {
        c[20 + off..24 + off].copy_from_slice(&value.to_le_bytes());
    }
    for off in (0x30..=0xc0).step_by(24) { c[20 + off] = 0xff; }
    c
}

fn clock_request(seq: u16, high: bool) -> [u8; 236] {
    let mut c = state_clock_request(seq, if high { CoreState::Nominal } else { CoreState::Idle });
    // Startup low request 62 orders domains in reverse; runtime request 181 does not.
    if !high {
        let first: [u8; 12] = c[40..52].try_into().unwrap();
        c.copy_within(64..76, 40);
        c[64..76].copy_from_slice(&first);
    }
    c
}

fn state_clock_request(seq: u16, state: CoreState) -> [u8; 236] {
    let mut c = transition_request(0x0d, 11, seq);
    c[36] = 3;
    let values = state.clocks();
    let clocks = [(0x1000u32, values[0]), (0x4000, values[1]), (0x8000, values[2])];
    for (i, (domain, khz)) in clocks.into_iter().enumerate() {
        let off = 40 + i * 12;
        c[off..off + 4].copy_from_slice(&domain.to_le_bytes());
        c[off + 4..off + 8].copy_from_slice(&khz.to_le_bytes());
    }
    c[20 + 0xa4] = 1;
    let (uv, noise_uv) = state.voltage();
    for (off, value) in [(0xac, uv), (0xb0, noise_uv)] { c[20 + off..24 + off].copy_from_slice(&value.to_le_bytes()); }
    c
}

fn frequency_control_request(seq: u16) -> [u8; 236] {
    let mut c = transition_request(0x0d, 10, seq);
    c[4..6].copy_from_slice(&52u16.to_le_bytes());
    c[36..52].copy_from_slice(&[3, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 4, 0, 0, 0]);
    c
}

fn power_load_request(seq: u16, thermal: bool) -> [u8; 236] {
    let mut c = transition_request(if thermal { 0x14 } else { 0x18 }, 2, seq);
    c[4..6].copy_from_slice(&40u16.to_le_bytes());
    c[36] = u8::from(thermal);
    c
}

fn power_setup_request(seq: u16) -> [u8; 236] {
    let mut c = transition_request(0x18, 4, seq);
    c[4..6].copy_from_slice(&232u16.to_le_bytes());
    for (o, v) in [(36, 0x5d00_0420u32), (40, 0x0b00_0006), (48, 0xc00),
        (52, 0x0100_0000), (64, 0x0100_160b), (72, 0x0017_0b00)] {
        c[o..o + 4].copy_from_slice(&v.to_le_bytes());
    }
    c
}

fn perf_notify_request(seq: u16) -> [u8; 236] {
    let mut c = transition_request(0x13, 10, seq);
    c[20] = 3;
    c[4..6].copy_from_slice(&232u16.to_le_bytes());
    // Original request 70 describes the completed low transition, not a new clock target.
    for (o, v) in [(40, 278_000u32), (52, 1_088_000), (64, 405_000), (76, 1_088_000),
        (88, 810_000), (100, 600_000), (112, 540_000), (124, 405_000), (136, 1)] {
        c[o..o + 4].copy_from_slice(&v.to_le_bytes());
    }
    c
}

fn thermal_request(seq: u16, function: u8, body: &[u32]) -> [u8; 236] {
    let mut c = transition_request(0x14, function, seq);
    c[4..6].copy_from_slice(&(36 + body.len() as u16 * 4).to_le_bytes());
    for (i, v) in body.iter().enumerate() { c[36 + i * 4..40 + i * 4].copy_from_slice(&v.to_le_bytes()); }
    c
}

fn script_fingerprint(b: &[u8]) -> u64 {
    b.iter().fold(0xcbf2_9ce4_8422_2325, |h, &v| (h ^ u64::from(v)).wrapping_mul(0x100_0000_01b3))
}

#[derive(Clone, Copy, Debug)]
enum MemoryPhase { BootLow, High, Runtime2505, Runtime810, RuntimeLow }

impl MemoryPhase {
    fn clock(self) -> u32 {
        match self {
            Self::BootLow | Self::RuntimeLow => 405_000,
            Self::High => 3_504_000,
            Self::Runtime2505 => 2_505_000,
            Self::Runtime810 => 810_000,
        }
    }
}

fn memory_script(fwr: &dyn Firmware, phase: MemoryPhase) -> Result<&[u8]> {
    let (name, size, fingerprint) = match phase {
        MemoryPhase::BootLow => ("pmu/seq-low.bin", 556, 0x8c8d3841b95b7267u64),
        MemoryPhase::High => ("pmu/seq-high.bin", 1056, 0x21c0fbed922e9aa8u64),
        MemoryPhase::RuntimeLow => ("pmu/runtime-seq-low.bin", 748, 0xe8b655d1b4f18bfa),
        MemoryPhase::Runtime2505 => ("pmu/runtime-seq-2505.bin", 780, 0xc9f0e8bb69abea65),
        MemoryPhase::Runtime810 => ("pmu/runtime-seq-810.bin", 976, 0xda19e7f5a4362c07),
    };
    let b = fwr.need(name)?;
    // shortcut: exact captured MX250/VBIOS scripts only; derive new scripts for another board.
    if b.len() != size || script_fingerprint(b) != fingerprint {
        return Err(GpuError::Acr("PMU unrecognized memory script", b.len() as u32));
    }
    Ok(b)
}

const MEMORY_CPU: [(&str, usize, u64); 11] = [
    ("pmu/memory-pre-low.bin", 18144, 0xcf716e9bb49b6ed),
    ("pmu/memory-post-low.bin", 72, 0x47998f26aa23641e),
    ("pmu/memory-pre-high.bin", 96, 0x81e532706caa8cbe),
    ("pmu/memory-post-high.bin", 72, 0xbada8e33a8f95869),
    ("pmu/memory-init.bin", 648, 0x9ae669ecff02fbff),
    ("pmu/runtime-memory-pre-low.bin", 84, 0x758f3cf0c3fbd72a),
    ("pmu/runtime-memory-post-low.bin", 144, 0x884b89291dc5c533),
    ("pmu/runtime-memory-pre-2505.bin", 84, 0xde9882796389c0fb),
    ("pmu/runtime-memory-post-2505.bin", 156, 0x34b7eee75d547600),
    ("pmu/runtime-memory-pre-810.bin", 84, 0xe7f0d189681b49e5),
    ("pmu/runtime-memory-post-810.bin", 156, 0x0bfaa624a25d0adb),
];

fn memory_cpu_data(fwr: &dyn Firmware, index: usize) -> Result<&[u8]> {
    let (name, size, fingerprint) = MEMORY_CPU[index];
    let b = fwr.need(name)?;
    if b.len() != size || script_fingerprint(b) != fingerprint {
        return Err(GpuError::Acr("PMU unrecognized memory CPU data", b.len() as u32));
    }
    Ok(b)
}

fn memory_cpu<P: Platform + ?Sized>(g: &Gpu<'_, P>, fwr: &dyn Firmware, index: usize) -> Result<()> {
    let b = memory_cpu_data(fwr, index)?;
    for row in b.chunks_exact(12) {
        let a = u32::from_le_bytes(row[..4].try_into().unwrap());
        let v = u32::from_le_bytes(row[4..8].try_into().unwrap());
        let delay = u32::from_le_bytes(row[8..].try_into().unwrap());
        g.p.delay_us(delay);
        g.wr(a, v);
        g.rd(a);
    }
    if TRACE {
        g.p.log(format_args!("PMU: memory CPU phase {index}, {} recorded writes", b.len() / 12));
    }
    Ok(())
}

fn memory_transition<P: Platform + ?Sized>(g: &Gpu<'_, P>, f: &Falcon<'_, P>, surface: u64,
    fwr: &dyn Firmware, phase: MemoryPhase, seq: u16) -> Result<()> {
    let (pre, post) = match phase {
        MemoryPhase::BootLow => (0, 1),
        MemoryPhase::High => (2, 3),
        MemoryPhase::RuntimeLow => (5, 6),
        MemoryPhase::Runtime2505 => (7, 8),
        MemoryPhase::Runtime810 => (9, 10),
    };
    let b = memory_script(fwr, phase)?;
    memory_cpu(g, fwr, pre)?;
    g.vwrite(surface + 0x206f60, b);
    let mut c = transition_request(2, 0, seq);
    c[20] = 1;
    c[4..6].copy_from_slice(&52u16.to_le_bytes());
    c[44..48].copy_from_slice(&(b.len() as u32).to_le_bytes());
    // 12 scratch registers, including script timer slots 10 and 11; not a script offset.
    c[48..52].copy_from_slice(&48u32.to_le_bytes());
    send_rpc(g, f, surface, &c, seq, 0)?;
    let mut reply = [0; 32];
    let slot = (f.rd(0x4b0) + 15) % 16;
    g.vread(surface + 0x200 + u64::from(slot) * 2048 + 20, &mut reply);
    let polls = u32::from_le_bytes(reply[20..24].try_into().unwrap());
    if TRACE || reply[16] != 0 || polls != 0 {
        g.p.log(format_args!("PMU: memory SEQ {phase:?} result {:02x?}", reply));
    }
    if reply[16] != 0 || polls != 0 {
        for a in [0x900974, 0x901974, 0x9a0000, 0x9a0280, 0x9a0300, 0x9a0584, 0x9a0910, 0x9a0914, 0xd638] {
            g.p.log(format_args!("PMU: memory failure register {a:#x} = {:#x}", g.rd(a)));
        }
        return Err(GpuError::Acr("PMU memory SEQ script failure", polls | u32::from(reply[16]) << 24));
    }
    memory_cpu(g, fwr, post)?;
    if TRACE {
        for a in [0x132000, 0x132004, 0x132020, 0x132024, 0x132030, 0x137320, 0x137330, 0x1373f0, 0x1373f4, 0x9a0200] {
            g.p.log(format_args!("PMU: memory register {a:#x} = {:#x}", g.rd(a)));
        }
    }
    let measured = measure_clock(g, true)?;
    let expected = phase.clock();
    if measured.abs_diff(expected) > expected / 10 {
        return Err(GpuError::Acr("PMU memory clock not achieved", measured));
    }
    Ok(())
}

/// Degrees C from which the card is shut down.
pub const OVERTEMPERATURE: u32 = 85;

fn temperature<P: Platform + ?Sized>(g: &Gpu<'_, P>) -> Result<u32> {
    let t = g.rd(0x20460);
    if t & 0x2000_0000 == 0 || (t & 0x1fff8) >> 8 > 125 {
        return Err(GpuError::Acr("PMU invalid temperature sensor", t));
    }
    Ok((t & 0x1fff8) >> 8)
}

fn reclock<P: Platform + ?Sized>(g: &mut Gpu<'_, P>, f: &Falcon<'_, P>, surface: u64, fwr: &dyn Firmware) -> Result<()> {
    // Any temperature at which the card may run. A laptop that slept overnight in a cold room wakes below 20 C, one that is
    // closed during a game above 70 C.
    if temperature(g)? >= OVERTEMPERATURE {
        return Err(GpuError::Acr("PMU overtemperature at reclock", g.rd(0x20460)));
    }
    // Recorded THERM requests 32/33/37/38 initialize sensing and event handling.
    for (i, (function, body)) in [(6, &[0, 0, 0][..]), (3, &[0x4186f][..]), (10, &[1][..]), (4, &[1][..])].iter().enumerate() {
        let seq = 30 + i as u16;
        let c = thermal_request(seq, *function, body);
        g.p.log(format_args!("PMU: THERM setup before {:#x}/{:#x}/{:#x}", g.rd(0x20154), g.rd(0x201e0), g.rd(0x20460)));
        send_rpc(g, f, surface, &c, seq, 0)?;
        g.p.log(format_args!("PMU: THERM setup after {:#x}/{:#x}/{:#x}", g.rd(0x20154), g.rd(0x201e0), g.rd(0x20460)));
    }
    let delta = 4;
    let before = read_clocks(g, f, surface, 30 + delta)?;
    clock_registers(g);
    hardware_clock(g)?;
    memory_cpu(g, fwr, 4)?;
    // NVIDIA requests 60/62/63: sanity-check and apply the recorded 675 mV low state.
    send_rpc(g, f, surface, &voltage_request(31 + delta, true, false), 31 + delta, 0)?;
    memory_transition(g, f, surface, fwr, MemoryPhase::BootLow, 61)?;
    send_rpc(g, f, surface, &voltage_request(32 + delta, false, false), 32 + delta, 0)?;
    send_rpc(g, f, surface, &clock_request(33 + delta, false), 33 + delta, 0)?;
    let after = read_clocks(g, f, surface, 34 + delta)?;
    clock_registers(g);
    let measured_low = hardware_clock(g)?;
    g.p.log(format_args!("PMU: low-state counter before {before} after {after} kHz; requested API-domain 0x1000 = 278000 kHz"));
    if !(250_200..=305_800).contains(&measured_low) {
        return Err(GpuError::Acr("PMU unexpected low clock", measured_low));
    }
    // Isolate THERM LOAD: prior PMGR LOAD activated an uninitialized VFE input.
    send_rpc(g, f, surface, &power_load_request(35 + delta, true), 35 + delta, 0)?;
    send_rpc(g, f, surface, &power_setup_request(36 + delta), 36 + delta, 0)?;
    send_rpc(g, f, surface, &perf_notify_request(37 + delta), 37 + delta, 0)?;
    send_rpc(g, f, surface, &power_load_request(38 + delta, false), 38 + delta, 0)?;
    // Recorded requests 76/77/78: FLL target first, then the associated voltage transition.
    send_rpc(g, f, surface, &voltage_request(39 + delta, true, true), 39 + delta, 0)?;
    send_rpc(g, f, surface, &clock_request(40 + delta, true), 40 + delta, 0)?;
    send_rpc(g, f, surface, &voltage_request(41 + delta, false, true), 41 + delta, 0)?;
    memory_transition(g, f, surface, fwr, MemoryPhase::High, 62)?;
    // NVIDIA request 86 enables the closed-loop frequency controllers after the transition.
    send_rpc(g, f, surface, &frequency_control_request(42 + delta), 42 + delta, 0)?;
    {
        let mut c = perf_notify_request(63);
        for (o, v) in [(36, 3u32), (40, 3_037_000), (52, 2_986_000), (64, 3_504_000), (76, 2_733_000),
            (88, 1_296_000), (124, 1_080_000), (136, 3)] { c[o..o+4].copy_from_slice(&v.to_le_bytes()); }
        send_rpc(g, f, surface, &c, 63, 0)?;
    }
    // Native request 90 configures the RM thermal service, releasing its startup lock.
    let b = fwr.need("pmu/thermal-rm-init-body.bin")?;
    if b.len() != 168 || b[30..34] != [0xde, 0x10, 0x13, 0x1d] || b[167] != 1 {
        return Err(GpuError::Acr("PMU thermal RM board config", b.len() as u32));
    }
    let seq = 43 + delta;
    let mut c = transition_request(8, 4, seq);
    c[4..6].copy_from_slice(&204u16.to_le_bytes());
    c[36..204].copy_from_slice(b);
    send_rpc(g, f, surface, &c, seq, 0)?;
    clock_registers(g);
    hardware_clock(g)?;
    let mut voltage = transition_request(0x0e, 4, 44 + delta);
    voltage[4..6].copy_from_slice(&44u16.to_le_bytes());
    send_rpc(g, f, surface, &voltage, 44 + delta, 0)?;
    let mut reply = [0; 24];
    g.vread(surface + 0x8200 + u64::from((f.rd(0x4b4) + 15) % 16) * 2048 + 20, &mut reply);
    g.p.log(format_args!("PMU: voltage readback {:02x?}", reply));
    let high = read_clocks(g, f, surface, 45 + delta)?;
    clock_registers(g);
    let measured_high = hardware_clock(g)?;
    g.p.log(format_args!("PMU: high-state counter {high} kHz; requested API-domain 0x1000 = 3037000 kHz"));
    if !(2_733_300..=3_340_700).contains(&measured_high) { return Err(GpuError::Acr("PMU high clock not achieved", measured_high)); }
    Ok(())
}

fn acr_request(seq: u16, falcon: Option<u32>) -> [u8; 236] {
    let mut c = transition_request(0x0a, if falcon.is_some() { 2 } else { 0 }, seq);
    c[4..6].copy_from_slice(&44u16.to_le_bytes());
    c[36..40].copy_from_slice(&falcon.unwrap_or(1).to_le_bytes());
    c[40..44].copy_from_slice(&u32::from(falcon.is_some()).to_le_bytes());
    c
}

/// ACR function 1 (WRITE_CBC_BASE in nvgpu's pmuif/acr.h); request 52 of the native trace.
fn cbc_request(seq: u16, base: u32) -> [u8; 40] {
    let mut c = transition_request(0x0a, 1, seq);
    c[4..6].copy_from_slice(&40u16.to_le_bytes());
    c[36..40].copy_from_slice(&base.to_le_bytes());
    c[..40].try_into().unwrap()
}

// NVIDIA nvgpu gp106_get_rate_cntr: 27000 crystal cycles at 27 MHz = 1 ms.
fn hardware_clock<P: Platform + ?Sized>(g: &Gpu<'_, P>) -> Result<u32> {
    measure_clock(g, false)
}

fn measure_clock<P: Platform + ?Sized>(g: &Gpu<'_, P>, memory: bool) -> Result<u32> {
    // NVIDIA nvgpu gp106: DRAM recovered clock /4, same crystal-cycle counter format.
    let (ctrl, count, source, scale, name) = if memory { (0x132128, 0x13212c, 0x3000_0000, 4, "DRAM") }
        else { (0x132924, 0x132928, 0x7000_0000, 1, "GPC2") };
    let saved = g.rd(ctrl);
    g.wr(ctrl, 0x0100_0000);
    g.rd(ctrl);
    let reset = wait(g.p, "GPC counter reset", 10, || g.rd(count) == 0);
    let value = if reset.is_ok() {
        g.wr(ctrl, source | 0x0011_6978);
        g.rd(ctrl);
        g.p.delay_us(2000);
        g.rd(count)
    } else { 0 };
    g.wr(ctrl, 0x0100_0000);
    g.rd(ctrl);
    g.wr(ctrl, saved);
    g.rd(ctrl);
    reset?;
    if value == 0 || value == u32::MAX || value & 0xffff_0000 == 0xbadf_0000 {
        return Err(GpuError::Acr("PMU invalid clock counter", value));
    }
    let value = value.checked_mul(scale).ok_or(GpuError::Acr("PMU invalid clock counter", value))?;
    g.p.log(format_args!("PMU: independent {name} counter {value} kHz, saved cfg {saved:#x}"));
    Ok(value)
}

fn clock_registers<P: Platform + ?Sized>(g: &Gpu<'_, P>) {
    for a in (0x1e0200..0x1e0260).step_by(4).chain((0x20000..0x20300).step_by(4)).chain((0x20400..0x20800).step_by(4)).chain((0x137000..0x137400).step_by(4)) {
        g.p.log(format_args!("PMU: clock register {a:#x} = {:#010x}", g.rd(a)));
    }
    for a in [0x137f2c, 0x137100, 0x137120, 0x13713c, 0x137160, 0x137168,
        0x137180, 0x1371d0, 0x1371d8, 0x137270,
        0x136e04, 0x136e40, 0x136e44, 0x136e50, 0x136e54, 0x136e58,
        0x136404, 0x136440, 0x136444, 0x136450, 0x136454, 0x136458,
        0x1e0204, 0x1e0240, 0x1e0244, 0x1e0250, 0x1e0254, 0x1e0258,
        0x1e0604, 0x1e0640, 0x1e0644, 0x1e0650, 0x1e0654, 0x1e0658,
        0x20320, 0x20324, 0x20328, 0x2032c, 0x20330, 0x20334, 0x20340, 0x20344,
        0x20360, 0x20364, 0x20368, 0x2036c, 0x20370, 0x20374] {
        g.p.log(format_args!("PMU: clock register {a:#x} = {:#x}", g.rd(a)));
    }
}

fn start_surface<P: Platform + ?Sized>(g: &Gpu<'_, P>, surface: u64, inst: u64) -> Result<()> {
    let p = g.p;
    let f = Falcon::new(p, PMU_BASE);
    p.log(format_args!("PMU: FBIF after ACR {:#x}/{:#x}/{:#x}/{:#x}/{:#x}",
        f.rd(0xe00), f.rd(0xe04), f.rd(0xe08), f.rd(0xe0c), f.rd(0xe10)));
    // ACR resets PMU; RM installs these apertures after ACR has finished.
    for (i, cfg) in [4, 0, 4, 5, 6].iter().enumerate() {
        f.wr(0xe00 + i as u32 * 4, *cfg);
    }
    f.mask(0x048, 1, 1);
    f.mask(0x090, 0x10000, 0x10000);
    f.wr(0x480, 0x4000_0000 | (inst >> 12) as u32);
    wait(p, "PMU instance bind", 100, || f.rd(0x0dc) & 0x7000 == 0x5000 || f.rd(0x0dc) & 0x7000 == 0)?;
    f.wr(0x058, 2);
    wait(p, "PMU instance ack", 100, || f.rd(0x0dc) & 0x7000 == 0)?;
    f.wr(0x004, 8);
    f.load_dmem(0xffd0, &args());
    p.log(format_args!("PMU: startup surface pa {surface:#x} va {SURFACE_VA:#x}, inst {inst:#x}, cpuctl {:#x} bootvec {:#x}", f.rd(0x100), f.rd(0x104)));
    p.log(format_args!("PMU: FBIF configured {:#x}/{:#x}; pre-start fault {:#x}", f.rd(0xe00), f.rd(0xe04), g.rd(0x259c)));
    f.wr(0x104, 0x5e00);
    f.start_ls();
    let ready = wait(p, "PMU init FBQ", 1000, || f.rd(0x4c8) != f.rd(0x4cc));
    let head = f.rd(0x4c8);
    let tail = f.rd(0x4cc);
    let mut m = [0; 64];
    if tail < 16 { g.vread(surface + MSG_OFFSET + u64::from(tail) * 64, &mut m); }
    let mut pcs = [0; 16];
    let total = (f.rd(0x148) >> 16) & 0xff;
    let n = (total as usize).min(pcs.len());
    for (i, pc) in pcs[..n].iter_mut().enumerate() {
        f.wr(0x148, total - n as u32 + i as u32);
        *pc = f.rd(0x14c);
    }
    p.log(format_args!("PMU: init head {head:#x} tail {tail:#x} cpuctl {:#x} mbox {:#x}/{:#x} irq {:#x} falcon-exterr {:#x}/{:#x} PFIFO fault {:#x}; PC {:x?}",
        f.rd(0x100), f.rd(0x040), f.rd(0x044), f.rd(0x008), f.rd(0x168), f.rd(0x16c), g.rd(0x259c), &pcs[..n]));
    // Keep each line below both the FFI buffer and IOLog's line limit.
    for (i, chunk) in m.chunks(16).enumerate() {
        p.log(format_args!("PMU: first FBQ element +{:#04x} {:02x?}", i * 16, chunk));
    }
    p.log(format_args!("PMU: fault31 inst {:#x} va {:#x}/{:#x} info {:#x}; copied argv {:#x}/{:#x}/{:#x}",
        g.rd(0x29f0), g.rd(0x29f4), g.rd(0x29f8), g.rd(0x29fc),
        f.read_dmem32(0x1c80), f.read_dmem32(0x1c9c), f.read_dmem32(0x1ca4)));
    ready?;
    if head >= 16 || tail != 0 || !valid_init(&m) { return Err(GpuError::Acr("PMU invalid init RPC", head)); }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    // Gpu::new owns the single global VRAM allocator, including in MMIO mocks.
    static GPU_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn clock_counter_rejects_invalid_samples_and_restores_config() {
        use crate::io::{Env, Mmio, PciConfig};
        use crate::platform::DmaBuf;
        use crate::vbios::MmioWrite;
        use core::cell::Cell;
        struct Counter { config: Cell<u32>, sample: Cell<u32> }
        impl Mmio for Counter {
            fn rd32(&self, off: u32) -> u32 {
                match off {
                    crate::regs::DEVINIT_STATUS => crate::regs::DEVINIT_STATUS_DONE,
                    crate::regs::FB_MMU_LOCAL_MEMORY_RANGE => 0x108,
                    0x132128 | 0x132924 => self.config.get(),
                    0x13212c | 0x132928 => if self.config.get() == 0x0100_0000 { 0 } else { self.sample.get() },
                    _ => 0,
                }
            }
            fn len(&self) -> u64 { 16 << 20 }
        }
        impl MmioWrite for Counter {
            fn wr32(&self, off: u32, value: u32) {
                assert!(matches!(off, 0x132128 | 0x132924));
                self.config.set(value);
            }
        }
        impl Env for Counter {
            fn sleep_ms(&self, _: u32) {}
            fn log(&self, _: core::fmt::Arguments<'_>) {}
        }
        impl PciConfig for Counter { fn read32(&self, _: u16) -> u32 { 0 } }
        impl Platform for Counter {
            fn cfg_wr32(&self, _: u16, _: u32) { panic!("unexpected PCI write"); }
            fn dma_alloc(&self, _: usize) -> Option<DmaBuf> { None }
            unsafe fn dma_free(&self, _: DmaBuf) -> bool { panic!("unexpected DMA free in PMU counter model") }
        }
        let _gpu_lock = GPU_TEST_LOCK.lock().unwrap();
        let counter = Counter { config: Cell::new(0x20000), sample: Cell::new(0) };
        let g = Gpu::new(&counter).unwrap();
        for memory in [false, true] {
            for raw in [0, u32::MAX, 0xbadf_5040] {
                counter.sample.set(raw);
                assert_eq!(measure_clock(&g, memory), Err(GpuError::Acr("PMU invalid clock counter", raw)));
                assert_eq!(counter.config.get(), 0x20000);
            }
        }
        counter.sample.set(0x4000_0000);
        assert_eq!(measure_clock(&g, true), Err(GpuError::Acr("PMU invalid clock counter", 0x4000_0000)));
        assert_eq!(counter.config.get(), 0x20000);
        for (memory, raw, khz) in [(false, 3_442_832, 3_442_832), (true, 874_248, 3_496_992)] {
            counter.sample.set(raw);
            assert_eq!(measure_clock(&g, memory), Ok(khz));
            assert_eq!(counter.config.get(), 0x20000);
        }
    }

    #[test]
    fn invalid_resample_attempts_idle_before_reporting_failure() {
        use crate::io::{Env, Mmio, PciConfig};
        use crate::platform::DmaBuf;
        use crate::vbios::MmioWrite;
        use core::cell::Cell;
        struct Sensor(Cell<u32>);
        impl Mmio for Sensor {
            fn rd32(&self, off: u32) -> u32 {
                match off {
                    crate::regs::DEVINIT_STATUS => crate::regs::DEVINIT_STATUS_DONE,
                    crate::regs::FB_MMU_LOCAL_MEMORY_RANGE => 0x108,
                    0x20460 => self.0.get(),
                    // Reject the first RPC before any MMIO/VRAM write, so the
                    // request sequence proves that the Idle attempt was reached.
                    x if x == PMU_BASE + 0x4a4 => 16,
                    _ => 0,
                }
            }
            fn len(&self) -> u64 { 16 << 20 }
        }
        impl MmioWrite for Sensor {
            fn wr32(&self, _: u32, _: u32) { panic!("invalid queue must reject before writes"); }
        }
        impl Env for Sensor {
            fn sleep_ms(&self, _: u32) {}
            fn log(&self, _: core::fmt::Arguments<'_>) {}
        }
        impl PciConfig for Sensor { fn read32(&self, _: u16) -> u32 { 0 } }
        impl Platform for Sensor {
            fn cfg_wr32(&self, _: u16, _: u32) { panic!("unexpected PCI write"); }
            fn dma_alloc(&self, _: usize) -> Option<DmaBuf> { None }
            unsafe fn dma_free(&self, _: DmaBuf) -> bool { panic!("unexpected DMA free in PMU counter model") }
        }
        let _gpu_lock = GPU_TEST_LOCK.lock().unwrap();
        let sensor = Sensor(Cell::new(0));
        let g = Gpu::new(&sensor).unwrap();
        let mut pmu = Pmu { surface: 0, seq: 0, last_report: 0,
            state: CoreState::Boost, memory_clock: MemoryPhase::High.clock(), inst: 0, acr: None };
        assert_eq!(pmu.set_core(&g, CoreState::Boost), Err(GpuError::Acr("PMU RPC queue not empty", 16)));
        assert_eq!(pmu.seq, 1);
        assert_eq!(pmu.state, CoreState::Boost); // Failed RPC is never recorded as success.
        pmu.state = CoreState::Idle;
        for invalid in [0, 0x2000_0000 | (126 << 8), u32::MAX] {
            sensor.0.set(invalid);
            assert_eq!(pmu.set_core(&g, CoreState::Boost), Err(GpuError::Acr("PMU invalid temperature sensor", invalid)));
            assert_eq!(pmu.seq, 1); // Already Idle: retain the sensor error without RPC.
        }
        sensor.0.set(0x2000_0000 | (50 << 8));
        assert_eq!(pmu.set_core(&g, CoreState::Idle), Ok(50));
        let seq = pmu.seq;
        for (state, memory_clock) in [(CoreState::Nominal, 405_000), (CoreState::Idle, 3_504_000)] {
            pmu.state = state;
            pmu.memory_clock = memory_clock;
            assert_eq!(pmu.unload(&g), Err(GpuError::Acr("PMU unload requires idle clocks", memory_clock)));
            assert_eq!(pmu.seq, seq);
        }
    }

    #[test]
    fn runtime_memory_rejects_missing_truncated_and_unknown_data() {
        struct Bad<'a>(&'a [u8]);
        impl Firmware for Bad<'_> {
            fn get(&self, _: &str) -> Option<&[u8]> { Some(self.0) }
        }
        struct Missing;
        impl Firmware for Missing {
            fn get(&self, _: &str) -> Option<&[u8]> { None }
        }
        for (phase, size) in [(MemoryPhase::Runtime2505, 780), (MemoryPhase::Runtime810, 976), (MemoryPhase::RuntimeLow, 748)] {
            assert!(memory_script(&Missing, phase).is_err());
            let data = std::vec![0u8; size];
            for b in [&[][..], &data[..size - 1], &data[..]] {
                assert!(memory_script(&Bad(b), phase).is_err());
            }
        }
        for (i, &(_, size, _)) in MEMORY_CPU.iter().enumerate().skip(5) {
            assert!(memory_cpu_data(&Missing, i).is_err());
            let data = std::vec![0u8; size];
            assert!(memory_cpu_data(&Bad(&data[..size - 1]), i).is_err());
            assert!(memory_cpu_data(&Bad(&data), i).is_err());
        }
    }

    #[test]
    fn runtime_vf_requests_match_native_trace_byte_for_byte() {
        // t1-1016-1626 requests 180..182, 75..77, 104..106, 236 bytes each.
        // Captured NVIDIA data, not in every copy of the source.
        let Ok(trace) = std::fs::read(concat!(env!("CARGO_MANIFEST_DIR"), "/src/pmu-vf-trace.bin")) else { return };
        for (i, state) in [CoreState::Idle, CoreState::Nominal, CoreState::Boost].into_iter().enumerate() {
            let commands = [state_voltage_request(0, true, state), state_clock_request(0, state), state_voltage_request(0, false, state)];
            for (j, mut c) in commands.into_iter().enumerate() {
                let expected = &trace[(i * 3 + j) * 236..(i * 3 + j + 1) * 236];
                c[0] = expected[0]; c[11] = expected[11]; // queue slot and request sequence
                assert_eq!(c, expected, "{state:?} command {j}");
            }
        }
    }

    #[test]
    fn unload_request_matches_native_trace() {
        // t1-1016-1626 line 1280956, time 43595.946184; only slot is queue-dependent.
        let expected = [3, 0, 0, 0, 40, 0, 0, 0, 15, 12, 1, 22, 0, 0, 0, 0,
            20, 0, 0, 0, 0, 15, 1, 0, 27, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0];
        let mut c = unload_request(22);
        c[0] = 3;
        assert_eq!(c, expected);
        let m = [0x0f, 0x18, 0, 0, 0, 0x0f, 4, 0, 0, 0, 0x14, 0,
            0x7d, 1, 0x43, 0x4b, 0x20, 0xbd, 0xe3, 0xce, 0x16, 0, 0, 0];
        let mut message = [0; 64];
        message[..24].copy_from_slice(&m);
        let mut rpc = [0, 15, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0x27, 0, 0];
        assert!(valid_reply(&message, &rpc, &c, 381, 0));
        rpc[4] = 16;
        assert!(!valid_reply(&message, &rpc, &c, 381, 0));
        rpc[4] = 1;
        message[20] ^= 1;
        assert!(!valid_reply(&message, &rpc, &c, 381, 0));
    }

    #[test]
    fn power_policy_restart_does_not_wake_without_work() {
        let mut p = PowerPolicy::new();
        for now in [30_000_000_000, 30_100_000_000, 30_499_999_999, 30_500_000_000] {
            assert_eq!(p.target(now, false, 50), CoreState::Idle);
            assert!(p.memory_idle(now));
        }
        assert_eq!(p.target(31_000_000_000, true, 50), CoreState::Nominal);
        assert_eq!(p.target(31_100_000_000, true, 50), CoreState::Boost);
    }

    #[test]
    fn power_policy_separates_short_idle_from_memory_idle() {
        let mut p = PowerPolicy::new();
        assert_eq!(p.target(0, true, 50), CoreState::Nominal);
        assert_eq!(p.target(CORE_IDLE_NS - 1, false, 50), CoreState::Nominal);
        assert_eq!(p.target(CORE_IDLE_NS, false, 50), CoreState::Idle);
        assert!(!p.memory_idle(CORE_IDLE_NS));
        for now in [1_500_000_000, 3_000_000_000, 4_500_000_000, 6_000_000_000] {
            assert_eq!(p.target(now, true, 50), CoreState::Nominal);
            assert!(!p.memory_idle(now));
            assert_eq!(p.target(now + CORE_IDLE_NS, false, 50), CoreState::Idle);
            assert!(!p.memory_idle(now + CORE_IDLE_NS));
        }
        assert!(!p.memory_idle(6_000_000_000 + MEMORY_IDLE_NS - 1));
        assert!(p.memory_idle(6_000_000_000 + MEMORY_IDLE_NS));
        assert!(!p.memory_idle(0)); // A backwards GPU timer is not a deep idle.
        assert_eq!(p.target(12_000_000_000, true, 50), CoreState::Nominal);
        assert!(!p.memory_idle(12_000_000_000));
    }

    #[test]
    fn power_policy_hot_idle_does_not_delay_memory_downclock() {
        let mut p = PowerPolicy::new();
        p.target(0, true, 50);
        assert_eq!(p.target(CORE_IDLE_NS, false, 70), CoreState::Idle);
        assert!(p.memory_idle(CORE_IDLE_NS));
        p.observe_temperature(66);
        assert!(p.memory_idle(CORE_IDLE_NS));
        p.observe_temperature(65);
        assert!(!p.memory_idle(CORE_IDLE_NS));
    }

    #[test]
    fn power_policy_dwell_idle_and_temperature_hysteresis() {
        let mut p = PowerPolicy::new();
        assert_eq!(p.target(0, true, 50), CoreState::Nominal);
        assert_eq!(p.target(99_999_999, true, 50), CoreState::Nominal);
        assert_eq!(p.target(100_000_000, true, 50), CoreState::Boost);
        assert_eq!(p.target(150_000_000, false, 50), CoreState::Boost);
        assert_eq!(p.target(200_000_000, true, 70), CoreState::Nominal);
        assert_eq!(p.target(300_000_000, true, 67), CoreState::Nominal);
        assert_eq!(p.target(400_000_000, true, 65), CoreState::Boost);
        assert_eq!(p.target(500_000_000, true, 80), CoreState::Idle);
        assert_eq!(p.target(600_000_000, true, 75), CoreState::Nominal);
        assert_eq!(p.target(1_099_999_999, false, 50), CoreState::Nominal);
        assert_eq!(p.target(1_100_000_000, false, 50), CoreState::Idle);
        assert_eq!(p.target(1_200_000_000, true, 50), CoreState::Nominal);
        assert_eq!(p.target(1_300_000_000, true, 50), CoreState::Boost);
        // Timer regression cannot underflow into an immediate boost/idle transition.
        assert_eq!(p.target(0, true, 50), CoreState::Nominal);
    }

    #[test]
    fn thermal_resample_caps_transition_and_preserves_hysteresis() {
        let mut p = PowerPolicy::new();
        assert_eq!(p.target(0, true, 69), CoreState::Nominal);
        let requested = p.target(100_000_000, true, 69);
        assert_eq!(requested, CoreState::Boost);
        // A memory wake crosses 70 after policy selection, before the core RPC.
        assert_eq!(requested.at_temperature(70), CoreState::Nominal);
        p.observe_temperature(70);
        assert_eq!(p.target(200_000_000, true, 69), CoreState::Nominal);
        assert_eq!(p.target(300_000_000, true, 66), CoreState::Nominal);
        assert_eq!(p.target(400_000_000, true, 65), CoreState::Boost);
        assert_eq!(requested.at_temperature(69), CoreState::Boost);
        assert_eq!(requested.at_temperature(79), CoreState::Nominal);
        for state in [CoreState::Idle, CoreState::Nominal, CoreState::Boost] {
            for temp in [80, 85, 125] { assert_eq!(state.at_temperature(temp), CoreState::Idle); }
        }
        // The second sample can only reduce the policy's requested state.
        assert_eq!(CoreState::Idle.at_temperature(0), CoreState::Idle);
        assert_eq!(CoreState::Nominal.at_temperature(0), CoreState::Nominal);
    }

    #[test]
    fn script_fingerprint_matches_fnv1a_vectors() {
        assert_eq!(script_fingerprint(b""), 0xcbf29ce484222325);
        assert_eq!(script_fingerprint(b"hello"), 0xa430d84680aabd0b);
    }

    #[test]
    fn notifications_require_known_layout_and_checksum() {
        let bytes = [0x13,0x30,0,0,0,0x13,0,0,1,0,0x2c,0,0x50,0,0x64,0x12,0xc0,0x62,0x2e,0x17,0,0x10,0,0,3,0,0,0,0xd8,0x0f,0x36,0,0xff,0xff,0xff,0xff,3,0,0,0,0xd8,0x0f,0x36,0,0xff,0xff,0xff,0xff];
        let mut m = [0; 64];
        m[..bytes.len()].copy_from_slice(&bytes);
        assert!(valid_notification(&m));
        m[20] ^= 1;
        assert!(!valid_notification(&m));
        m[1] = 255;
        assert!(!valid_notification(&m));
        m[0] = 15;
        assert!(!valid_notification(&m));
    }

    #[test]
    fn startup_args_and_init_validation() {
        let a = args();
        assert_eq!(&a[0..4], &540_000_000u32.to_le_bytes());
        assert_eq!(&a[0x24..0x28], &0x2020_7a00u32.to_le_bytes());
        let mut m = [0; 64];
        m[..8].copy_from_slice(&[0x0f, 0x3c, 0, 0, 0, 0x0f, 0, 0]);
        let sum = m.chunks_exact(2).fold(0u16, |s, w| s.wrapping_add(u16::from_le_bytes([w[0], w[1]])));
        m[14..16].copy_from_slice(&sum.wrapping_neg().to_le_bytes());
        assert!(valid_init(&m));
        m[16] ^= 1;
        assert!(!valid_init(&m));
        m[16] ^= 1;
        m[4] = 1;
        assert!(!valid_init(&m));
    }

    #[test]
    fn negative_rpc_checks_status_sequence_and_checksum() {
        let b = first_request(false);
        assert_eq!(&b[4..8], &[0x24, 0, 0, 0]);
        assert_eq!(&b[16..24], &[20, 0, 0, 0, 0, 0x13, 0x10, 0]);
        assert!(b[28..].iter().all(|&v| v == 0));
        let mut m = [0; 64];
        m[..14].copy_from_slice(&[15, 24, 0, 0, 0, 15, 4, 0, 0, 0, 20, 0, 1, 0]);
        m[20] = 1;
        let sum = m[..24].chunks_exact(2).fold(0u16, |s, w| s.wrapping_add(u16::from_le_bytes([w[0], w[1]])));
        m[14..16].copy_from_slice(&sum.wrapping_neg().to_le_bytes());
        let mut rpc = [0; 16];
        rpc[..8].copy_from_slice(&[0, 0x13, 0x10, 0, 0x10, 1, 0, 0]);
        assert!(valid_reply(&m, &rpc, &first_request(false), 1, 1));
        rpc[5] = 0;
        assert!(!valid_reply(&m, &rpc, &first_request(false), 1, 1));
        rpc[5] = 1;
        m[20] = 2;
        assert!(!valid_reply(&m, &rpc, &first_request(false), 1, 1));
        m[20] = 1;
        let mut c = first_request(true);
        for (unit, flags) in [(2, 6), (0x0a, 14), (0x18, 9), (0x14, 12), (8, 12), (0x0d, 16), (0x0e, 16)] {
            c[21] = unit;
            rpc[..8].copy_from_slice(&[0, unit, 0, 0, flags, 0, 0, 0]);
            assert!(valid_reply(&m, &rpc, &c, 1, 0));
            rpc[4] ^= 1;
            assert!(!valid_reply(&m, &rpc, &c, 1, 0));
        }
        m[16] ^= 1;
        assert!(!valid_reply(&m, &rpc, &first_request(false), 1, 1));
    }

    #[test]
    fn power_setup_and_perf_notification_match_trace() {
        let c = power_setup_request(40);
        assert_eq!(&c[20..24], &[0, 0x18, 4, 0]);
        assert_eq!(&c[36..44], &[0x20, 4, 0, 0x5d, 6, 0, 0, 0x0b]);
        assert!(c[80..].iter().all(|&v| v == 0));
        let c = perf_notify_request(41);
        assert_eq!(&c[20..24], &[3, 0x13, 10, 0]);
        assert_eq!(u32::from_le_bytes(c[40..44].try_into().unwrap()), 278_000);
        assert_eq!(u32::from_le_bytes(c[64..68].try_into().unwrap()), 405_000);
        assert_eq!(c[136], 1);
        assert!(c[137..].iter().all(|&v| v == 0));
    }

    #[test]
    fn thermal_setup_keeps_recorded_payload_lengths() {
        for (f, b, size) in [(6, &[0, 0, 0][..], 48u16), (3, &[0x4186f][..], 40), (10, &[1][..], 40), (4, &[1][..], 40)] {
            let c = thermal_request(33, f, b);
            assert_eq!(c[21], 0x14);
            assert_eq!(c[22], f);
            assert_eq!(u16::from_le_bytes(c[4..6].try_into().unwrap()), size);
            assert_eq!(u32::from_le_bytes(c[36..40].try_into().unwrap()), b[0]);
            assert!(c[size as usize..].iter().all(|&v| v == 0));
        }
    }

    #[test]
    fn cbc_base_request_is_the_native_one() {
        // Queue slot 5; the archived timeline holds the SHA-256 of these bytes, zero-padded to 2 KiB:
        // 53b3b79d98e209210bfc43838037704f8b445831f6580c96d70b4aa413071c6c.
        let mut c = cbc_request(52, 0x7_fbe0);
        c[0] = 5;
        assert_eq!(c, [5, 0, 0, 0, 40, 0, 0, 0, 10, 12, 1, 52, 0, 0, 0, 0, 20, 0, 0, 0,
            0, 10, 1, 0, 0x1b, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xe0, 0xfb, 7, 0]);
    }

    #[test]
    fn acr_bootstrap_uses_recorded_rpc_layout() {
        let init = acr_request(30, None);
        assert_eq!(&init[20..28], &[0, 10, 0, 0, 0x1b, 0, 0, 0]);
        assert_eq!(&init[36..44], &[1, 0, 0, 0, 0, 0, 0, 0]);
        for fid in [2, 3] {
            let c = acr_request(31, Some(fid));
            assert_eq!(c[0], 14);
            assert_eq!(c[22], 2);
            assert_eq!(&c[36..44], &[fid as u8, 0, 0, 0, 1, 0, 0, 0]);
            assert!(c[44..].iter().all(|&v| v == 0));
        }
    }

    #[test]
    fn low_transition_uses_recorded_voltage_and_domains() {
        let v = voltage_request(32, false, false);
        assert_eq!(v[0], 15);
        assert_eq!(&v[20..28], &[0, 0x0e, 2, 0, 0x1b, 0, 0, 0]);
        assert_eq!(u32::from_le_bytes(v[48..52].try_into().unwrap()), 675_000);
        let c = clock_request(33, false);
        assert_eq!(c[0], 0);
        assert_eq!(c[36], 3);
        assert_eq!(u32::from_le_bytes(c[64..68].try_into().unwrap()), 0x1000);
        assert_eq!(u32::from_le_bytes(c[68..72].try_into().unwrap()), 278_000);
        assert!(c[76..184].iter().all(|&v| v == 0));
        assert_eq!(c[184], 1);
        let h = clock_request(36, true);
        assert_eq!(u32::from_le_bytes(h[40..44].try_into().unwrap()), 0x1000);
        assert_eq!(u32::from_le_bytes(h[44..48].try_into().unwrap()), 3_037_000);
        assert_eq!(u32::from_le_bytes(h[192..196].try_into().unwrap()), 931_250);
        assert_eq!(u32::from_le_bytes(h[196..200].try_into().unwrap()), 787_500);
    }

    #[test]
    fn load_requests_keep_queue_wrap_and_payload_bounds() {
        for thermal in [false, true] {
            let c = power_load_request(35, thermal);
            assert_eq!(c[21], if thermal { 0x14 } else { 0x18 });
            assert_eq!(c[22], 2);
            assert_eq!(&c[4..8], &[40, 0, 0, 0]);
            assert_eq!(c[36], u8::from(thermal));
            assert!(c[37..].iter().all(|&v| v == 0));
        }
        for i in 0..LOADS.len() {
            let c = load_request(i);
            let size = u16::from_le_bytes([c[4], c[5]]) as usize;
            assert_eq!(c[0], ((20 + i) % 16) as u8);
            assert_eq!(c[11], (21 + i) as u8);
            assert_eq!(c[8], c[21]);
            assert_eq!(&c[36..size], LOADS[i].2);
            assert!(c[size..].iter().all(|&v| v == 0));
        }
        assert_eq!(&load_request(6)[36..44], &[2, 0, 0, 0, 0x18, 0, 0, 0]);
        assert_eq!(&load_request(8)[20..28], &[0, 0x13, 2, 0, 0x1b, 0, 0, 0]);
    }

    #[test]
    fn object_bundle_rejects_load_commands_and_bad_layout() {
        let n = SURFACE_SIZE as usize;
        let mut b = std::vec![0; n + OBJECTS.len() * 2048];
        for (i, (unit, class)) in OBJECTS.into_iter().enumerate() {
            let mut c = first_request(true);
            c[8] = unit; c[21] = unit; c[36] = class;
            b[n + i * 2048..n + i * 2048 + c.len()].copy_from_slice(&c);
        }
        assert!(valid_objects(&b));
        b[n + 22] = 2;
        assert!(!valid_objects(&b));
        b[n + 22] = 0;
        b[0x10200] = 1;
        assert!(!valid_objects(&b));
        b[0x10200] = 0;
        assert!(!valid_objects(&b[..b.len() - 1]));
    }

}
