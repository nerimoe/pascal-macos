//! C ABI of the PascalGPU kext's Rust core. The kext owns IOKit objects and
//! passes a callback table; see `include/pascal_gpu_ffi.h`. All entry points
//! except `pgpu_version` and pure `pgpu_bindings_replace` must hold the kext lock.
#![no_std]

use core::cell::UnsafeCell;
use core::ffi::c_void;
use core::fmt::{self, Write};

use nvhw::chip::ChipId;
use nvhw::device::Device;
use nvhw::fw::Firmware;
use nvhw::io::{Env, Mmio, PciConfig, Sink, StackStr};
use nvhw::platform::{DmaBuf, Platform};
use nvhw::regs;
use nvhw::vbios::{self, MmioWrite, Vbios};

#[repr(C)]
pub struct PgOps {
    pub ctx: *mut c_void,
    pub cfg_read32: unsafe extern "C" fn(ctx: *mut c_void, off: u16) -> u32,
    pub cfg_write32: unsafe extern "C" fn(ctx: *mut c_void, off: u16, v: u32),
    pub bar0_read32: unsafe extern "C" fn(ctx: *mut c_void, off: u32) -> u32,
    pub bar0_write32: unsafe extern "C" fn(ctx: *mut c_void, off: u32, v: u32),
    pub bar0_len: u64,
    pub bar1: *mut u8,
    pub bar1_len: u64,
    pub sleep_ms: unsafe extern "C" fn(ctx: *mut c_void, ms: u32),
    pub delay_us: unsafe extern "C" fn(ctx: *mut c_void, us: u32),
    pub log: unsafe extern "C" fn(ctx: *mut c_void, msg: *const u8, len: usize),
    pub set_num: unsafe extern "C" fn(ctx: *mut c_void, path: *const u8, plen: usize, v: u64, bits: u8),
    pub set_text: unsafe extern "C" fn(ctx: *mut c_void, path: *const u8, plen: usize, v: *const u8, vlen: usize),
    pub set_flag: unsafe extern "C" fn(ctx: *mut c_void, path: *const u8, plen: usize, v: bool),
    /// Physically contiguous, zeroed, 4 KiB-aligned memory; false on allocation failure.
    pub dma_alloc: unsafe extern "C" fn(ctx: *mut c_void, size: u64, cpu: *mut *mut u8, bus: *mut u64) -> bool,
    pub dma_free: unsafe extern "C" fn(ctx: *mut c_void, cpu: *mut u8, bus: u64, size: u64) -> bool,
    /// Burst copy to/from the BAR1 copy window; false when the shell has no write-combined mapping.
    pub window_copy: unsafe extern "C" fn(ctx: *mut c_void, off: u32, cpu: *mut u8, len: u64, write: bool) -> bool,
    /// Page-aligned wired kernel memory for sleep backups; null on failure.
    pub mem_alloc: unsafe extern "C" fn(ctx: *mut c_void, size: u64) -> *mut u8,
    pub mem_free: unsafe extern "C" fn(ctx: *mut c_void, cpu: *mut u8, size: u64),
}

pub const PG_SKIP_DEVINIT: u32 = 1 << 0;
pub const PG_FORCE_DEVINIT: u32 = 1 << 1;
pub const PG_SKIP_GR: u32 = 1 << 2;
/// Leave the PCIe link at the rate the VBIOS chose (2.5 GT/s).
pub const PG_KEEP_LINK: u32 = 1 << 3;
/// Opt-in trace-matched signed PMU and full memory clock.
pub const PG_PMU: u32 = 1 << 4;
pub const PG_POWER: u32 = 1 << 5;

pub const PG_OK: i32 = 0;
pub const PG_NOT_GP108: i32 = 1;
pub const PG_BAD_VBIOS: i32 = 2;
pub const PG_DEVINIT_FAILED: i32 = 3;
pub const PG_POST_CHECK_FAILED: i32 = 4;
pub const PG_BRINGUP_FAILED: i32 = 5;
pub const PG_BAD_ARGS: i32 = -1;
pub const PG_NO_DEVICE: i32 = -2;
pub const PG_ERR: i32 = -3;

#[derive(Clone, Copy)]
struct Ops(&'static PgOps);

impl PciConfig for Ops {
    fn read32(&self, off: u16) -> u32 {
        unsafe { (self.0.cfg_read32)(self.0.ctx, off) }
    }
}

impl Mmio for Ops {
    fn rd32(&self, off: u32) -> u32 {
        unsafe { (self.0.bar0_read32)(self.0.ctx, off) }
    }
    fn len(&self) -> u64 {
        self.0.bar0_len
    }
}

impl MmioWrite for Ops {
    fn wr32(&self, off: u32, value: u32) {
        unsafe { (self.0.bar0_write32)(self.0.ctx, off, value) }
    }
}

impl Env for Ops {
    fn sleep_ms(&self, ms: u32) {
        unsafe { (self.0.sleep_ms)(self.0.ctx, ms) }
    }
    fn delay_us(&self, us: u32) {
        unsafe { (self.0.delay_us)(self.0.ctx, us) }
    }
    fn log(&self, args: fmt::Arguments<'_>) {
        let mut s = StackStr::<256>::new();
        let _ = s.write_fmt(args);
        let s = s.as_str();
        unsafe { (self.0.log)(self.0.ctx, s.as_ptr(), s.len()) }
    }
}

impl Sink for Ops {
    fn num(&mut self, path: &str, value: u64, bits: u8) {
        unsafe { (self.0.set_num)(self.0.ctx, path.as_ptr(), path.len(), value, bits) }
    }
    fn text(&mut self, path: &str, value: &str) {
        unsafe { (self.0.set_text)(self.0.ctx, path.as_ptr(), path.len(), value.as_ptr(), value.len()) }
    }
    fn flag(&mut self, path: &str, value: bool) {
        unsafe { (self.0.set_flag)(self.0.ctx, path.as_ptr(), path.len(), value) }
    }
}

impl Platform for Ops {
    fn cfg_wr32(&self, off: u16, v: u32) {
        unsafe { (self.0.cfg_write32)(self.0.ctx, off, v) }
    }
    fn dma_alloc(&self, size: usize) -> Option<DmaBuf> {
        let mut cpu = core::ptr::null_mut();
        let mut bus = 0;
        let size = size.next_multiple_of(4096);
        if unsafe { (self.0.dma_alloc)(self.0.ctx, size as u64, &mut cpu, &mut bus) } {
            Some(DmaBuf { cpu, iova: bus, size })
        } else {
            None
        }
    }
    unsafe fn dma_free(&self, buf: DmaBuf) -> bool {
        unsafe { (self.0.dma_free)(self.0.ctx, buf.cpu, buf.iova, buf.size as u64) }
    }
    fn backup_alloc(&self, size: usize) -> Option<DmaBuf> {
        let cpu = unsafe { (self.0.mem_alloc)(self.0.ctx, size as u64) };
        if cpu.is_null() { None } else { Some(DmaBuf { cpu, iova: 0, size }) }
    }
    unsafe fn backup_free(&self, buf: DmaBuf) -> bool {
        unsafe { (self.0.mem_free)(self.0.ctx, buf.cpu, buf.size as u64) };
        true
    }
    unsafe fn window_copy(&self, off: u32, cpu: *mut u8, len: usize, write: bool) -> bool {
        unsafe { (self.0.window_copy)(self.0.ctx, off, cpu, len as u64, write) }
    }
    fn bar1(&self) -> Option<(*mut u8, u64)> {
        if self.0.bar1.is_null() { None } else { Some((self.0.bar1, self.0.bar1_len)) }
    }
}

/// Firmware compiled in from linux-firmware's nvidia/gp108 (decompressed),
/// path given by PGPU_FW_DIR at build time.
struct EmbeddedFw;

macro_rules! fw_table {
    ($($name:literal),* $(,)?) => {
        impl Firmware for EmbeddedFw {
            fn get(&self, path: &str) -> Option<&[u8]> {
                #[cfg(feature = "pmu")]
                if let Some(b) = pmu_firmware(path) { return Some(b); }
                match path {
                    $($name => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/", $name))),)*
                    _ => None,
                }
            }
        }
    };
}

// Private firmware is included only in explicitly requested local PMU builds.
#[cfg(feature = "pmu")]
fn pmu_firmware(path: &str) -> Option<&'static [u8]> {
    match path {
        "pmu/image.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/image.bin"))),
        "pmu/desc.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/desc.bin"))),
        "pmu/sig.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/sig.bin"))),
        "pmu/sec2-image.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/sec2-image.bin"))),
        "pmu/sec2-desc.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/sec2-desc.bin"))),
        "pmu/sec2-sig.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/sec2-sig.bin"))),
        "pmu/acr-load.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/acr-load.bin"))),
        "pmu/object-setup.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/object-setup.bin"))),
        "pmu/seq-low.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/seq-low.bin"))),
        "pmu/seq-high.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/seq-high.bin"))),
        "pmu/thermal-rm-init-body.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/thermal-rm-init-body.bin"))),
        "pmu/memory-init.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/memory-init.bin"))),
        "pmu/memory-pre-low.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/memory-pre-low.bin"))),
        "pmu/memory-post-low.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/memory-post-low.bin"))),
        "pmu/memory-pre-high.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/memory-pre-high.bin"))),
        "pmu/memory-post-high.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/memory-post-high.bin"))),
        "pmu/runtime-seq-2505.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/runtime-seq-2505.bin"))),
        "pmu/runtime-seq-810.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/runtime-seq-810.bin"))),
        "pmu/runtime-seq-low.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/runtime-seq-low.bin"))),
        "pmu/runtime-memory-pre-2505.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/runtime-memory-pre-2505.bin"))),
        "pmu/runtime-memory-post-2505.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/runtime-memory-post-2505.bin"))),
        "pmu/runtime-memory-pre-810.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/runtime-memory-pre-810.bin"))),
        "pmu/runtime-memory-post-810.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/runtime-memory-post-810.bin"))),
        "pmu/runtime-memory-pre-low.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/runtime-memory-pre-low.bin"))),
        "pmu/runtime-memory-post-low.bin" => Some(include_bytes!(concat!(env!("PGPU_FW_DIR"), "/pmu/runtime-memory-post-low.bin"))),
        _ => None,
    }
}

fw_table!(
    "acr/bl.bin",
    "acr/ucode_load.bin",
    "acr/unload_bl.bin",
    "acr/ucode_unload.bin",
    "sec2/desc.bin",
    "sec2/image.bin",
    "sec2/sig.bin",
    "gr/fecs_bl.bin",
    "gr/fecs_inst.bin",
    "gr/fecs_data.bin",
    "gr/fecs_sig.bin",
    "gr/gpccs_bl.bin",
    "gr/gpccs_inst.bin",
    "gr/gpccs_data.bin",
    "gr/gpccs_sig.bin",
    "gr/sw_nonctx.bin",
    "gr/sw_ctx.bin",
    "gr/sw_bundle_init.bin",
    "gr/sw_method_init.bin",
);

struct Global<T>(UnsafeCell<Option<T>>);
unsafe impl<T> Sync for Global<T> {}

static OPS: Global<Ops> = Global(UnsafeCell::new(None));
static DEV: Global<Device<'static, Ops>> = Global(UnsafeCell::new(None));

fn dev() -> Option<&'static mut Device<'static, Ops>> {
    unsafe { (*DEV.0.get()).as_mut() }
}

fn err_text<T: fmt::Debug>(e: T) -> StackStr<96> {
    let mut s = StackStr::new();
    let _ = write!(s, "{e:?}");
    s
}

/// Identify, devinit, and (unless PG_SKIP_GR) bring up the whole GPU.
///
/// # Safety
/// `ops` must stay valid for the lifetime of the driver; `vbios` readable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pgpu_init(ops: *const PgOps, vbios: *const u8, vbios_len: usize, flags: u32) -> i32 {
    let Some(ops) = (unsafe { ops.as_ref() }) else { return PG_BAD_ARGS };
    if vbios.is_null() {
        return PG_BAD_ARGS;
    }
    let image = unsafe { core::slice::from_raw_parts(vbios, vbios_len) };
    unsafe { *OPS.0.get() = Some(Ops(ops)) };
    let o: &'static Ops = unsafe { (*OPS.0.get()).as_ref().unwrap() };
    let mut s = *o;

    let chip = ChipId::from_boot0(o.rd32(regs::PMC_BOOT_0));
    s.text("ChipName", chip.name());
    s.num("ChipRevision", chip.revision.into(), 8);
    if !chip.is_gp108() {
        o.log(format_args!("not a GP108 (chipset {:#x}); stopping", chip.chipset));
        return PG_NOT_GP108;
    }
    s.num("VBIOS/Bytes", vbios_len as u64, 32);
    s.num("VBIOS/FNV1a64", vbios::fnv1a64(image, 0, vbios_len as u32), 64);
    let vb = match Vbios::new(image) {
        Ok(v) => v,
        Err(e) => {
            s.text("VBIOS/Error", err_text(e).as_str());
            return PG_BAD_VBIOS;
        }
    };
    let pmu = flags & PG_PMU != 0;
    // ACPI returns the 182272-byte ROM, without the host dump's trailing region.
    if pmu && (!cfg!(feature = "pmu") || vbios_len != 182272
        || vbios::fnv1a64(image, 0, vbios_len as u32) != 0xef32_5483_a934_b3a3) {
        o.log(format_args!("PMU requires the private local build and the pinned MX250 VBIOS"));
        return PG_BAD_ARGS;
    }
    if flags & PG_SKIP_DEVINIT == 0 {
        let result = if pmu { nvhw::devinit::post_for_pmu(o, o, &vb) }
            else { nvhw::devinit::post(o, o, &vb, flags & PG_FORCE_DEVINIT != 0) };
        match result {
            Ok(r) => {
                s.text("Devinit/Result", if r.already_posted { "already-posted" } else { "ran" });
                s.num("Devinit/WaitMs", r.wait_ms.into(), 32);
            }
            Err(e) => {
                s.text("Devinit/Result", err_text(e).as_str());
                return PG_DEVINIT_FAILED;
            }
        }
    }
    let posted = o.rd32(regs::DEVINIT_STATUS) & regs::DEVINIT_STATUS_DONE != 0;
    let vram = regs::vidmem_size(o.rd32(regs::FB_MMU_LOCAL_MEMORY_RANGE));
    s.flag("Posted", posted);
    s.num("VRAMBytes", vram, 64);
    if !posted || vram == 0 {
        return PG_POST_CHECK_FAILED;
    }
    if flags & PG_KEEP_LINK == 0 {
        if let Some(c) = nvhw::pcie::link_to_max(o) {
            s.num("PCIe/SpeedBefore", c.before.into(), 32);
            s.num("PCIe/SpeedAfter", c.after.into(), 32);
            s.num("PCIe/Width", c.width.into(), 32);
            o.log(format_args!("PCIe: link speed code {} -> {} (target {}), width x{}", c.before, c.after, c.target, c.width));
        }
    }
    if flags & PG_SKIP_GR != 0 {
        return PG_OK;
    }
    let result = if pmu { Device::bringup_pmu(o, &EmbeddedFw) } else { Device::bringup(o, &EmbeddedFw) };
    match result {
        Ok(mut d) => {
            if flags & PG_POWER != 0 {
                if let Err(e) = d.enable_power_policy() {
                    o.log(format_args!("power policy setup failed: {e:?}"));
                    return PG_BRINGUP_FAILED;
                }
            }
            s.num("CompressionLines", d.g.cbc.map_or(0, |c| c.lines).into(), 32);
            s.num("GR/GPCs", d.gr.gpc_nr.into(), 32);
            s.num("GR/TPCs", d.gr.tpc_total.into(), 32);
            s.num("GR/ContextBytes", d.gr.gr_size.into(), 32);
            s.text("Bringup", "ready");
            unsafe { *DEV.0.get() = Some(d) };
            PG_OK
        }
        Err(e) => {
            s.text("Bringup", err_text(e).as_str());
            o.log(format_args!("bring-up failed: {e:?}"));
            PG_BRINGUP_FAILED
        }
    }
}

#[repr(C)]
pub struct PgInfo {
    pub chipset: u32,
    pub revision: u32,
    pub gpc_count: u32,
    pub tpc_count: u32,
    pub vram_size: u64,
    pub bar1_size: u64,
    pub va_start: u64,
    pub va_end: u64,
    /// Lossless compression works: PG_CAP_COMPRESSION
    pub caps: u32,
    pub pad: u32,
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pgpu_query_info(out: *mut PgInfo) -> i32 {
    let (Some(d), Some(out)) = (dev(), unsafe { out.as_mut() }) else { return PG_NO_DEVICE };
    let id = ChipId::from_boot0(d.g.rd(regs::PMC_BOOT_0));
    *out = PgInfo {
        chipset: id.chipset.into(),
        revision: id.revision.into(),
        gpc_count: d.gr.gpc_nr,
        tpc_count: d.gr.tpc_total,
        vram_size: d.g.vram_size,
        bar1_size: d.g.p.bar1().map(|b| b.1).unwrap_or(0),
        va_start: nvhw::device::USER_VA_START,
        va_end: nvhw::gr::KERNEL_VA_BASE,
        caps: d.g.cbc.is_some().into(),
        pad: 0,
    };
    PG_OK
}

macro_rules! with_dev {
    ($d:ident, $body:expr) => {{
        let Some($d) = dev() else { return PG_NO_DEVICE };
        match $body {
            Ok(_) => PG_OK,
            Err(e) => {
                $d.g.p.log(format_args!("{}: {:?}", stringify!($body), e));
                PG_ERR
            }
        }
    }};
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_space_new() -> i32 {
    let Some(d) = dev() else { return PG_NO_DEVICE };
    match d.space_new() {
        Ok(s) => s as i32,
        Err(e) => {
            d.g.p.log(format_args!("space_new: {e:?}"));
            PG_ERR
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_space_free(s: u32) -> i32 {
    with_dev!(d, d.space_free(s))
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_space_idle(s: u32) -> i32 {
    let Some(d) = dev() else { return PG_NO_DEVICE };
    match d.space_idle(s) {
        Ok(idle) => i32::from(idle),
        Err(e) => { d.g.p.log(format_args!("space_idle: {e:?}")); PG_ERR }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pgpu_bindings_replace(old: *const nvhw::bindings::Binding, count: usize,
    next: *mut nvhw::bindings::Binding, capacity: usize, va: u64, size: u64, handle: u32) -> i32 {
    use nvhw::bindings::{self, Error, MAX_BINDINGS};
    if (old.is_null() && count != 0) || next.is_null() || count > MAX_BINDINGS || capacity > MAX_BINDINGS {
        return PG_BAD_ARGS;
    }
    let old = if count == 0 { &[] } else { unsafe { core::slice::from_raw_parts(old, count) } };
    let next = unsafe { core::slice::from_raw_parts_mut(next, capacity) };
    match bindings::replace(old, next, va, size, handle) {
        Ok(n) => n as i32,
        Err(Error::Invalid) => PG_BAD_ARGS,
        Err(Error::Full) => PG_ERR,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pgpu_vram_alloc(size: u64, align: u64, out: *mut u64) -> i32 {
    let Some(out) = (unsafe { out.as_mut() }) else { return PG_BAD_ARGS };
    with_dev!(d, d.vram_alloc(size, align).map(|a| *out = a))
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_vram_free(addr: u64, size: u64, align: u64) {
    if let Some(d) = dev() {
        d.vram_free(addr, size, align)
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pgpu_vram_runs(total: *mut u64) -> u64 {
    let (largest, sum) = dev().map_or((0, 0), |d| d.g.vram_runs());
    if let Some(t) = unsafe { total.as_mut() } { *t = sum; }
    largest
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pgpu_bind_pages(s: u32, va: u64, pages: *const u64, n: usize, sys: bool, kind: u8) -> i32 {
    if pages.is_null() {
        return PG_BAD_ARGS;
    }
    let pages = unsafe { core::slice::from_raw_parts(pages, n) };
    with_dev!(d, d.bind_pages(s, va, pages, sys, kind))
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_bind_vram(s: u32, va: u64, addr: u64, len: u64, kind: u8) -> i32 {
    with_dev!(d, d.bind_vram(s, va, addr, len, kind))
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_bind_done(s: u32) -> i32 {
    with_dev!(d, d.bind_done(s))
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_unbind(s: u32, va: u64, len: u64) -> i32 {
    with_dev!(d, d.unbind(s, va, len))
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_chan_new(s: u32, ce: bool) -> i32 {
    let Some(d) = dev() else { return PG_NO_DEVICE };
    match d.chan_new(s, ce) {
        Ok(c) => c as i32,
        Err(e) => {
            d.g.p.log(format_args!("chan_new: {e:?}"));
            PG_ERR
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_chan_space(c: u32) -> i32 {
    dev().and_then(|d| d.chan_space(c)).map(|s| s as i32).unwrap_or(PG_ERR)
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_chan_free(c: u32) -> i32 {
    with_dev!(d, d.chan_free(c))
}

#[repr(C)]
pub struct PgExecEntry {
    pub va: u64,
    pub dwords: u32,
    pub flags: u32,
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pgpu_exec(c: u32, entries: *const PgExecEntry, n: usize, seq: *mut u64) -> i32 {
    let Some(seq) = (unsafe { seq.as_mut() }) else { return PG_BAD_ARGS };
    if n > 32 || (n > 0 && entries.is_null()) {
        return PG_BAD_ARGS;
    }
    let mut v = [(0u64, 0u32, 0u32); 32];
    for (i, slot) in v.iter_mut().enumerate().take(n) {
        let e = unsafe { &*entries.add(i) };
        if e.dwords == 0 || e.dwords >= 1 << 21 || e.va & 3 != 0 {
            return PG_BAD_ARGS;
        }
        *slot = (e.va, e.dwords, e.flags);
    }
    with_dev!(d, d.exec(c, &v[..n]).map(|s| *seq = s))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn pgpu_completed(c: u32, out: *mut u64) -> i32 {
    let Some(out) = (unsafe { out.as_mut() }) else { return PG_BAD_ARGS };
    with_dev!(d, d.completed(c).map(|v| *out = v))
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_poll_errors() -> u32 {
    dev().map(|d| d.service()).unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_runtime_failed() -> bool {
    dev().map_or(true, |d| d.runtime_failed())
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_suspend() -> i32 { with_dev!(d, d.suspend()) }

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_resume_check() -> i32 { with_dev!(d, d.resume_check()) }

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_resume() -> i32 { with_dev!(d, d.resume()) }

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_pmu_restart_probe() -> i32 { with_dev!(d, d.restart_pmu_probe()) }

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_cold_prepare() -> i32 { with_dev!(d, d.prepare_cold()) }

/// # Safety
/// The retained VBIOS must be readable for `vbios_len` bytes; DMA remains off.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pgpu_cold_resume_check(vbios: *const u8, vbios_len: usize, flags: u32) -> i32 {
    if vbios.is_null() || vbios_len != 182272 { return PG_BAD_VBIOS; }
    let image = unsafe { core::slice::from_raw_parts(vbios, vbios_len) };
    if !cfg!(feature = "pmu") || vbios::fnv1a64(image, 0, vbios_len as u32) != 0xef32_5483_a934_b3a3 {
        return PG_BAD_VBIOS;
    }
    let vb = match Vbios::new(image) { Ok(vb) => vb, Err(_) => return PG_BAD_VBIOS };
    with_dev!(d, (|| {
        d.cold_resume_check()?;
        let report = nvhw::devinit::post_for_pmu(d.g.p, d.g.p, &vb)
            .map_err(|_| nvhw::gpu::GpuError::Gr("cold resume devinit", 0))?;
        d.g.p.log(format_args!("cold resume: DMA-off devinit {report:?}"));
        // After a power loss the link is back at the 2.5 GT/s the VBIOS chose.
        if flags & PG_KEEP_LINK == 0 {
            if let Some(c) = nvhw::pcie::link_to_max(d.g.p) {
                d.g.p.log(format_args!("cold resume: PCIe link speed code {} -> {}, width x{}", c.before, c.after, c.width));
            }
        }
        Ok::<(), nvhw::gpu::GpuError>(())
    })())
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_cold_resume() -> i32 { with_dev!(d, d.resume_cold()) }

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_cold_retry() -> i32 { with_dev!(d, d.retry_cold()) }

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_cold_loss_probe() -> i32 { with_dev!(d, d.poison_cold_probe()) }

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_sleep_failed() {
    if let Some(d) = dev() { d.sleep_failed(); }
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_power_tick() {
    if let Some(d) = dev() { d.power_tick(); }
}

/// Accumulated GPU busy ns and the GPU timer at the last power sample (both 0 without a device).
#[unsafe(no_mangle)]
pub extern "C" fn pgpu_busy_ns() -> u64 { dev().map_or(0, |d| d.busy_time().0) }

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_busy_mark_ns() -> u64 { dev().map_or(0, |d| d.busy_time().1) }

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_irq_enable() {
    if let Some(d) = dev() {
        d.irq_enable();
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_irq() -> u32 {
    dev().map(|d| d.irq()).unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_chan_error(c: u32) -> u32 {
    dev().map(|d| d.chan_error(c)).unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_timestamp() -> u64 {
    dev().map(|d| d.timestamp()).unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "C" fn pgpu_version() -> *const u8 {
    concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr()
}

/// Length of the PCI ROM image chain at the start of `vbios` (0 if there is
/// none). The laptop's own ACPI `_ROM` answers every offset of its padded
/// region, while the VM SSDT stops at the chain end; trimming to the chain
/// gives both the same pinned image. Pure: no kext lock needed.
///
/// # Safety
/// `vbios` must be readable for `vbios_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pgpu_vbios_chain_len(vbios: *const u8, vbios_len: usize) -> usize {
    if vbios.is_null() || vbios_len == 0 || vbios_len > u32::MAX as usize { return 0; }
    let image = unsafe { core::slice::from_raw_parts(vbios, vbios_len) };
    vbios::walk_images(image, 0, |_| {}) as usize
}

unsafe extern "C" {
    fn pascal_rust_panic(msg: *const u8, len: usize) -> !;
}

#[panic_handler]
fn on_panic(info: &core::panic::PanicInfo<'_>) -> ! {
    let mut s = StackStr::<256>::new();
    let _ = write!(s, "{info}");
    let s = s.as_str();
    unsafe { pascal_rust_panic(s.as_ptr(), s.len()) }
}
