//! PGRAPH bring-up on GP108 and a minimal PASCAL_COMPUTE_B launch.
//! docs/spec/gp108-acr-gr-compute.md §6-§8 (nouveau engine/gr/{gf100,gm200,gp100,
//! gp102,gp107}.c, ctxgf100.c and friends; NVK nvk_cmd_dispatch.c; NAK qmd.rs).

use crate::fw::{self, Firmware};
use crate::gpu::{Channel, Core, GpuError, Gpu, Result, Vmm};
use crate::platform::{DmaBuf, Platform};
use crate::push::Push;
use crate::sec2::Sec2;
use crate::top::Kind;

const GPC_MAX: usize = 4;

fn gpc(g: u32, r: u32) -> u32 {
    0x500000 + g * 0x8000 + r
}
fn ppc(g: u32, p: u32, r: u32) -> u32 {
    0x503000 + g * 0x8000 + p * 0x200 + r
}
fn tpc(g: u32, t: u32, r: u32) -> u32 {
    0x504000 + g * 0x8000 + t * 0x800 + r
}
fn rop(u: u32, r: u32) -> u32 {
    0x410000 + u * 0x400 + r
}

// gp107_grctx constants
const PAGEPOOL_SIZE: u64 = 0x20000;
const BUNDLE_SIZE: u64 = 0x3000;
const ATTRIB_NR: u32 = 0x540;
const ALPHA_NR: u32 = 0x800;
const ALPHA_NR_MAX: u32 = 0xc00;
const GFXP_NR: u32 = 0xe94;
const FUNC_GPC_NR: u32 = 2;
const FUNC_TPC_NR: u32 = 3;
const FUNC_PPC_NR: u32 = 1;

/// Shared GR buffer VAs and the standalone bring-up test context VAs.
/// Device channels place their context/MMIO list in their own per-channel slot.
/// Kernel-owned VA window just below 1 TiB (FECS fails on context pointers
/// above the 40-bit range); user space gets
/// everything below KERNEL_VA_BASE.
pub const KERNEL_VA_BASE: u64 = 0xf0_0000_0000;
pub const VA_PAGEPOOL: u64 = KERNEL_VA_BASE;
pub const VA_BUNDLE: u64 = KERNEL_VA_BASE + 0x10_0000;
pub const VA_ATTRIB: u64 = KERNEL_VA_BASE + 0x100_0000;
pub const VA_MMIO: u64 = KERNEL_VA_BASE + 0x200_0000;
pub const VA_CTX: u64 = KERNEL_VA_BASE + 0x300_0000;
pub const VA_GOLDEN_SCRATCH: u64 = KERNEL_VA_BASE + 0x400_0000;
/// Per-channel kernel objects (GPFIFO, fence page, fence pushes).
pub const VA_CHAN_BASE: u64 = KERNEL_VA_BASE + 0x1000_0000;
const CB_RESERVED: u64 = 0x80000;

pub struct Gr {
    pub gpc_nr: u32,
    pub tpc_nr: [u32; GPC_MAX],
    pub tpc_total: u32,
    pub tpc_max: u32,
    pub ppc_nr: [u32; GPC_MAX],
    pub ppc_mask: [u32; GPC_MAX],
    pub ppc_tpc_nr: [u32; GPC_MAX],
    pub ppc_tpc_max: u32,
    pub rop_nr: u32,
    pub row_off: u32,
    pub tile: [u8; 32],
    pub sm: [(u32, u32); 32],
    pub sm_nr: u32,
    pub pagepool: u64,
    pub bundle: u64,
    pub attrib: u64,
    pub attrib_size: u64,
    pub gr_size: u32,
    pub engine_id: u32,
    pub runlist: u8,
    /// golden context image (system memory copy)
    pub golden: Option<DmaBuf>,
    /// {addr, data} pairs every channel's context replays (gf100 "mmio list")
    pub mmio: [(u32, u32); 32],
    pub mmio_nr: usize,
}

impl<'a, P: Platform + ?Sized> Gpu<'a, P> {
    fn wait_bits(&self, what: &'static str, reg: u32, mask: u32, want: u32, ms: u32) -> Result<()> {
        crate::gpu::wait(self.p, what, ms, || self.rd(reg) & mask == want)
    }
}

impl Gr {
    /// gf100_gr_oneinit + GP108 resource allocation.
    pub fn oneinit<P: Platform + ?Sized>(g: &mut Gpu<'_, P>) -> Result<Self> {
        let e = g.top.find(Kind::Gr).ok_or(GpuError::NoEngine("GR"))?;
        let mut gr = Gr {
            gpc_nr: g.rd(0x409604) & 0x1f,
            tpc_nr: [0; GPC_MAX],
            tpc_total: 0,
            tpc_max: 0,
            ppc_nr: [0; GPC_MAX],
            ppc_mask: [0; GPC_MAX],
            ppc_tpc_nr: [0; GPC_MAX],
            ppc_tpc_max: 0,
            rop_nr: g.rd(0x12006c) & 0xf,
            row_off: 0,
            tile: [0xff; 32],
            sm: [(0, 0); 32],
            sm_nr: 0,
            pagepool: 0,
            bundle: 0,
            attrib: 0,
            attrib_size: 0,
            gr_size: 0,
            engine_id: u32::from(e.engine.unwrap_or(0)),
            runlist: e.runlist.unwrap_or(0),
            golden: None,
            mmio: [(0, 0); 32],
            mmio_nr: 0,
        };
        g.p.log(format_args!(
            "GR probe: 0x409604 {:#x} 0x12006c {:#x} gpc0 0x2608 {:#x} 0xc30 {:#x} PMC_ENABLE {:#x}",
            g.rd(0x409604), g.rd(0x12006c), g.rd(gpc(0, 0x2608)), g.rd(gpc(0, 0xc30)), g.rd(0x200)
        ));
        if gr.gpc_nr == 0 || gr.gpc_nr as usize > GPC_MAX {
            return Err(GpuError::Gr("gpc count", gr.gpc_nr));
        }
        for i in 0..gr.gpc_nr {
            let n = g.rd(gpc(i, 0x2608)) & 0x1f;
            if n == 0 || n > 8 {
                return Err(GpuError::Gr("tpc count", n));
            }
            gr.tpc_nr[i as usize] = n;
            gr.tpc_total += n;
            gr.tpc_max = gr.tpc_max.max(n);
            let m = g.rd(gpc(i, 0xc30));
            if m != 0 {
                gr.ppc_nr[i as usize] = 1;
                gr.ppc_mask[i as usize] = 1;
                gr.ppc_tpc_nr[i as usize] = (m & 0xff).count_ones();
                gr.ppc_tpc_max = gr.ppc_tpc_max.max(gr.ppc_tpc_nr[i as usize]);
            }
        }
        gr.oneinit_tiles();
        for t in 0..gr.tpc_max {
            for i in 0..gr.gpc_nr {
                if t < gr.tpc_nr[i as usize] {
                    gr.sm[gr.sm_nr as usize] = (i, t);
                    gr.sm_nr += 1;
                }
            }
        }
        gr.attrib_size = u64::from(
            ((ALPHA_NR_MAX * gr.tpc_total + gr.gpc_nr * GFXP_NR * FUNC_PPC_NR * gr.ppc_tpc_max) * 0x20).next_multiple_of(128),
        );
        gr.pagepool = g.valloc(PAGEPOOL_SIZE, 0x1000)?;
        gr.bundle = g.valloc(BUNDLE_SIZE, 0x1000)?;
        gr.attrib = g.valloc(gr.attrib_size.next_multiple_of(0x1000), 0x1000)?;
        g.p.log(format_args!(
            "GR: {} GPC, TPC {:?} (total {}), PPC mask {:?}, ROPs {}, tiles {:?} row_off {}, attrib {:#x}, runlist {}",
            gr.gpc_nr,
            &gr.tpc_nr[..gr.gpc_nr as usize],
            gr.tpc_total,
            &gr.ppc_mask[..gr.gpc_nr as usize],
            gr.rop_nr,
            &gr.tile[..gr.tpc_total as usize],
            gr.row_off,
            gr.attrib_size,
            gr.runlist
        ));
        Ok(gr)
    }

    /// gf100_gr_oneinit_tiles
    fn oneinit_tiles(&mut self) {
        const PRIMES: [u32; 17] = [3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47, 53, 59, 61];
        self.row_off = match self.tpc_total {
            15 => 6,
            14 => 5,
            13 => 2,
            11 => 7,
            10 => 6,
            7 | 5 => 1,
            3 => 2,
            2 | 1 => 1,
            t => PRIMES.iter().copied().find(|p| t % p != 0).unwrap_or(3),
        };
        let n = self.gpc_nr as usize;
        let mut map = [0usize; GPC_MAX];
        for (i, m) in map.iter_mut().enumerate().take(n) {
            *m = i;
        }
        // bubble sort by TPC count, highest first (core has no sort)
        let mut sorted = false;
        while !sorted {
            sorted = true;
            for i in 0..n.saturating_sub(1) {
                if self.tpc_nr[map[i + 1]] > self.tpc_nr[map[i]] {
                    map.swap(i, i + 1);
                    sorted = false;
                }
            }
        }
        let mul = if (self.gpc_nr * self.tpc_max) & 1 != 0 { 2i64 } else { 1 };
        let denom = i64::from(self.gpc_nr * self.tpc_max) * mul;
        let mut frac = [0i64; GPC_MAX];
        let mut run = [0i64; GPC_MAX];
        for i in 0..n {
            frac[i] = i64::from(self.tpc_nr[map[i]] * self.gpc_nr) * mul;
            run[i] = frac[i] + i as i64 * i64::from(self.tpc_max) * mul - denom / 2;
        }
        let mut i = 0;
        while i < self.tpc_total as usize {
            for j in 0..n {
                if run[j] * 2 >= denom {
                    if i < self.tpc_total as usize {
                        self.tile[i] = map[j] as u8;
                    }
                    i += 1;
                    run[j] += frac[j] - denom;
                } else {
                    run[j] += frac[j];
                }
            }
        }
    }

    /// gf100_gr_wait_idle
    pub fn wait_idle<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>) -> Result<()> {
        crate::gpu::wait(g.p, "gr idle", 2000, || {
            g.rd(0x400700);
            let enabled = g.rd(0x200) & 0x1000 != 0;
            let ctxsw = g.rd(0x2640 + self.engine_id * 8) & 0x8000 != 0;
            let busy = g.rd(0x40060c) & 1 != 0;
            !enabled || (!busy && !ctxsw)
        })
    }

    /// FECS method interface (gf100_gr_fecs_*): returns 0x409800 on success.
    fn fecs<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>, mthd: u32, data: u32, clear: u32, ok: u32, err: u32) -> Result<u32> {
        g.mask(0x409800, clear, 0);
        g.wr(0x409500, data);
        g.wr(0x409504, mthd);
        let mut v = 0;
        crate::gpu::wait(g.p, "fecs method", 2000, || {
            v = g.rd(0x409800);
            v & (ok | err) != 0
        })?;
        if v & err != 0 {
            return Err(GpuError::Gr("fecs method error", mthd));
        }
        Ok(v)
    }

    /// NvGrResetWar + gf100_gr_init + gf100_gr_init_ctxctl_ext.
    pub fn init<P: Platform + ?Sized, F: Firmware + ?Sized>(&mut self, g: &mut Gpu<'_, P>, sec2: &mut Sec2, fwr: &F) -> Result<()> {
        self.init_inner(g, Some(sec2), fwr)
    }

    /// ACR has already prepared FECS/GPCCS; resetting GR here would erase them.
    pub fn init_prepared<P: Platform + ?Sized, F: Firmware + ?Sized>(&mut self, g: &mut Gpu<'_, P>, fwr: &F) -> Result<()> {
        self.init_inner(g, None, fwr)
    }

    fn init_inner<P: Platform + ?Sized, F: Firmware + ?Sized>(&mut self, g: &mut Gpu<'_, P>, mut sec2: Option<&mut Sec2>, fwr: &F) -> Result<()> {
        let p = g.p;
        if sec2.is_some() {
            g.mask(0x200, 0x1000, 0);
            g.rd(0x200);
            p.sleep_ms(50);
            g.mask(0x200, 0x1000, 0x1000);
            g.rd(0x200);
        }

        g.mask(0x400500, 0x0001_0001, 0);
        // gm200_gr_init_gpc_mmu
        g.wr(0x418880, g.rd(0x100c80) & 0xf000_1fff);
        g.wr(0x418890, 0);
        g.wr(0x418894, 0);
        g.wr(0x4188b4, g.rd(0x100cc8));
        g.wr(0x4188b8, g.rd(0x100ccc));
        g.wr(0x4188b0, g.rd(0x100cc4));
        for (a, d) in fw::av_list(fwr.need("gr/sw_nonctx.bin")?) {
            g.wr(a, d);
        }
        self.wait_idle(g)?;
        g.wr(0x503018, 1);

        // gf117_gr_init_zcull
        let tile_nr = FUNC_GPC_NR * FUNC_TPC_NR;
        let mut bank = [0u32; GPC_MAX];
        let mut i = 0;
        while i < tile_nr {
            let mut data = 0;
            for j in 0..8 {
                if i + j >= self.tpc_total {
                    break;
                }
                let t = self.tile[(i + j) as usize] as usize;
                data |= bank[t] << (j * 4);
                bank[t] += 1;
            }
            g.wr(0x418980 + (i / 8) * 4, data);
            i += 8;
        }
        let per = 0x80_0000u32.div_ceil(self.tpc_total);
        for gi in 0..self.gpc_nr {
            g.wr(gpc(gi, 0x914), (self.row_off << 8) | self.tpc_nr[gi as usize]);
            g.wr(gpc(gi, 0x910), 0x40000 | self.tpc_total);
            g.wr(gpc(gi, 0x918), per);
        }
        g.wr(0x41bfd4, per);

        g.wr(0x4188ac, g.rd(0x100800));
        g.wr(0x41833c, g.rd(0x100804));
        let fbp = g.rd(0x12006c) & 0xf;
        g.mask(0x408850, 0xf, fbp);
        g.mask(0x408958, 0xf, fbp);
        let mut pes = 0;
        for gi in 0..self.gpc_nr {
            pes |= (g.rd(gpc(gi, 0xc50)) & 0xf) << (gi * 4);
        }
        g.wr(0x4181d0, pes);
        g.wr(0x400500, 0x0001_0001);
        g.wr(0x400100, 0xffff_ffff);
        g.wr(0x40013c, 0xffff_ffff);
        g.wr(0x400124, 0x0000_0002);
        g.wr(0x409c24, 0x000e_0002);
        g.wr(0x405848, 0xc000_0000);
        g.mask(0x40584c, 1, 1);
        for r in [0x404000, 0x404600, 0x408030, 0x406018, 0x404490] {
            g.wr(r, 0xc000_0000);
        }
        g.wr(0x407020, 0x4000_0000);
        g.wr(0x405840, 0xc000_0000);
        g.wr(0x405844, 0x00ff_ffff);
        g.mask(0x419cc0, 8, 8);
        for gi in 0..self.gpc_nr {
            for t in 0..self.tpc_nr[gi as usize] {
                g.wr(tpc(gi, t, 0x48c), 0xc000_0000);
            }
        }
        for gi in 0..self.gpc_nr {
            if self.ppc_mask[gi as usize] & 1 != 0 {
                g.wr(ppc(gi, 0, 0x038), 0xc000_0000);
            }
        }
        for gi in 0..self.gpc_nr {
            for r in [0x420, 0x900, 0x1028, 0x824] {
                g.wr(gpc(gi, r), 0xc000_0000);
            }
            for t in 0..self.tpc_nr[gi as usize] {
                g.wr(tpc(gi, t, 0x508), 0xffff_ffff);
                g.wr(tpc(gi, t, 0x50c), 0xffff_ffff);
                g.wr(tpc(gi, t, 0x224), 0xc000_0000);
                g.wr(tpc(gi, t, 0x084), 0xc000_0000);
                g.wr(tpc(gi, t, 0x430), 0xc000_0000);
                g.wr(tpc(gi, t, 0x644), 0x00df_fffe);
                g.wr(tpc(gi, t, 0x64c), 0x0000_0105);
            }
            g.wr(gpc(gi, 0x2c90), 0xffff_ffff);
            g.wr(gpc(gi, 0x2c94), 0xffff_ffff);
        }
        for r in 0..self.rop_nr {
            g.wr(rop(r, 0x144), 0x4000_0000);
            g.wr(rop(r, 0x070), 0x4000_0000);
            g.wr(rop(r, 0x204), 0xffff_ffff);
            g.wr(rop(r, 0x208), 0xffff_ffff);
        }
        for r in [0x400108, 0x400138, 0x400118, 0x400130, 0x40011c, 0x400134] {
            g.wr(r, 0xffff_ffff);
        }

        // gf100_gr_init_ctxctl_ext
        if let Some(sec2) = sec2.as_mut() {
            sec2.bootstrap_falcon(g, crate::acr::FALCON_FECS)?;
            sec2.bootstrap_falcon(g, crate::acr::FALCON_GPCCS)?;
        }
        g.wr(0x409800, 0);
        g.wr(0x41a10c, 0);
        g.wr(0x40910c, 0);
        crate::falcon::Falcon::new(p, 0x41a000).start_ls();
        crate::falcon::Falcon::new(p, 0x409000).start_ls();
        if g.wait_bits("fecs ready", 0x409800, 1, 1, 2000).is_err() {
            self.dump(g);
            return Err(GpuError::Gr("FECS not ready", g.rd(0x409800)));
        }
        g.wr(0x409800, 0);
        g.wr(0x409500, 0x7fff_ffff);
        g.wr(0x409504, 0x21);
        g.wr(0x409800, 0);
        g.wr(0x409500, 0);
        g.wr(0x409504, 0x10);
        let mut size = 0;
        crate::gpu::wait(p, "ctx size", 2000, || {
            size = g.rd(0x409800);
            size != 0
        })?;
        self.gr_size = size;
        p.log(format_args!("GR: FECS/GPCCS running, context image {size:#x} bytes"));
        Ok(())
    }

    fn mmio_wr<P: Platform + ?Sized>(&mut self, g: &Gpu<'_, P>, a: u32, d: u32) {
        g.wr(a, d);
        if self.mmio_nr < self.mmio.len() {
            self.mmio[self.mmio_nr] = (a, d);
            self.mmio_nr += 1;
        }
    }

    /// Maps the global GR buffers into a channel address space (PRIV).
    pub fn map_buffers<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, vmm: &Vmm) -> Result<()> {
        vmm.map_flags(g, VA_PAGEPOOL, self.pagepool, PAGEPOOL_SIZE, false, true)?;
        vmm.map_flags(g, VA_BUNDLE, self.bundle, BUNDLE_SIZE, false, true)?;
        vmm.map_flags(g, VA_ATTRIB, self.attrib, self.attrib_size.next_multiple_of(0x1000), false, true)
    }

    /// gf100_grctx_generate on a channel instance block `inst` whose VMM has
    /// the GR buffers mapped (`map_buffers`).
    pub fn golden<P: Platform + ?Sized, F: Firmware + ?Sized>(&mut self, g: &mut Gpu<'_, P>, vmm: &Vmm, inst: u64, fwr: &F) -> Result<()> {
        let p = g.p;
        g.wr(0x404170, 0x12);
        g.wait_bits("fe power", 0x404170, 0x10, 0, 2000)?;
        g.wr(0x409614, 0x70);
        p.delay_us(10);
        g.mask(0x409614, 0x700, 0x700);
        p.delay_us(10);
        g.rd(0x409614);
        g.wr(0x404170, 0x10);
        g.wait_bits("fe power", 0x404170, 0x10, 0, 2000)?;
        g.wr(0x40802c, 1);

        let len = (CB_RESERVED + u64::from(self.gr_size)).next_multiple_of(0x1000);
        let data = g.valloc(len, 0x1000)?;
        vmm.map(g, VA_GOLDEN_SCRATCH, data, len, false)?;
        let ctx_va = VA_GOLDEN_SCRATCH + CB_RESERVED;
        g.vwr(inst + 0x210, ctx_va as u32 | 4);
        g.vwr(inst + 0x214, (ctx_va >> 32) as u32);
        self.fecs(g, 0x03, 0x8000_0000 | (inst >> 12) as u32, 0x30, 0x10, 0x20)?;
        g.vwr(data + 0x1c, 1);
        g.vwr(data + 0x20, 0);
        g.vwr(data + 0x28, 0);
        g.vwr(data + 0x2c, 0);

        for (a, d) in fw::aiv_list(fwr.need("gr/sw_ctx.bin")?) {
            g.wr(a, d);
        }
        self.wait_idle(g)?;
        let idle_timeout = g.rd(0x404154);
        g.wr(0x404154, 0);

        self.mmio_nr = 0;
        let pp = (VA_PAGEPOOL >> 8) as u32;
        self.mmio_wr(g, 0x40800c, pp);
        self.mmio_wr(g, 0x408010, 0x8007_d800);
        self.mmio_wr(g, 0x419004, pp);
        self.mmio_wr(g, 0x419008, 0);
        let bcb = (VA_BUNDLE >> 8) as u32;
        self.mmio_wr(g, 0x408004, bcb);
        self.mmio_wr(g, 0x408008, 0x8000_0000 | (BUNDLE_SIZE >> 8) as u32);
        self.mmio_wr(g, 0x418e24, bcb);
        self.mmio_wr(g, 0x418e28, 0x8000_0030);
        self.mmio_wr(g, 0x4064c8, (0x180u32.min((BUNDLE_SIZE / 0x20) as u32) << 16) | 0x300);
        let acb = (VA_ATTRIB >> 12) as u32;
        self.mmio_wr(g, 0x418810, 0x8000_0000 | acb);
        self.mmio_wr(g, 0x419848, 0x1000_0000 | acb);
        self.mmio_wr(g, 0x419c2c, 0x1000_0000 | acb);
        self.mmio_wr(g, 0x419b00, acb);
        self.mmio_wr(g, 0x419b04, 0x8000_0000 | (self.attrib_size >> 7) as u32);
        // gp102_grctx_generate_attrib
        self.mmio_wr(g, 0x405830, ATTRIB_NR);
        self.mmio_wr(g, 0x40585c, ALPHA_NR);
        self.mmio_wr(g, 0x4064c4, ((ALPHA_NR / 4) << 16) | 0xffff);
        let mut ao = 0;
        let mut bo = ALPHA_NR_MAX * self.tpc_total;
        let mut n = 0;
        for gi in 0..self.gpc_nr {
            for pi in 0..FUNC_PPC_NR {
                if self.ppc_mask[gi as usize] & (1 << pi) != 0 {
                    let tn = self.ppc_tpc_nr[gi as usize];
                    let as_ = ALPHA_NR * tn;
                    let bs = ATTRIB_NR * self.ppc_tpc_max;
                    let gs = GFXP_NR * self.ppc_tpc_max;
                    self.mmio_wr(g, ppc(gi, pi, 0xc0), gs);
                    self.mmio_wr(g, gpc(gi, 0xc44 + pi * 4), bs);
                    self.mmio_wr(g, ppc(gi, pi, 0xf4), bo);
                    self.mmio_wr(g, ppc(gi, pi, 0xf0), bs);
                    bo += gs;
                    self.mmio_wr(g, ppc(gi, pi, 0xe4), as_);
                    self.mmio_wr(g, ppc(gi, pi, 0xf8), ao);
                    ao += ALPHA_NR_MAX * tn;
                    self.mmio_wr(g, 0x418ea0 + n * 4, bs);
                }
                n += 1;
            }
        }
        self.mmio_wr(g, 0x4181e4, 0x100);
        self.mmio_wr(g, 0x41befc, 0x100);

        // unkn (gk104)
        for (r, b) in [(0x418c6c, 1), (0x41980c, 0x10), (0x41be08, 4), (0x4064c0, 0x8000_0000), (0x405800, 0x0800_0000), (0x419c00, 8)] {
            g.mask(r, b, b);
        }
        self.floorsweep(g);
        self.wait_idle(g)?;

        // gf100_gr_icmd(sw_bundle_init)
        g.wr(0x400208, 0x8000_0000);
        let mut last: Option<u32> = None;
        for (a, d) in fw::av_list(fwr.need("gr/sw_bundle_init.bin")?) {
            if last != Some(d) {
                g.wr(0x400204, d);
                last = Some(d);
            }
            g.wr(0x400200, a);
            if a & 0xffff == 0xe100 {
                self.wait_idle(g)?;
            }
            g.wait_bits("icmd", 0x400700, 4, 0, 2000)?;
        }
        g.wr(0x400208, 0);
        g.wr(0x404154, idle_timeout);
        // gf100_gr_mthd(sw_method_init)
        let mut last: Option<u32> = None;
        for (a, d) in fw::av_list(fwr.need("gr/sw_method_init.bin")?) {
            if last != Some(d) {
                g.wr(0x40448c, d);
                last = Some(d);
            }
            g.wr(0x404488, 0x8000_0000 | a);
        }
        g.mask(0x419a3c, 0x14, 0);
        self.wait_idle(g)?;

        self.fecs(g, 0x09, 0x8000_0000 | (inst >> 12) as u32, 0x3, 0x1, 0x2)?;
        g.mask(0x409b00, 0x8000_0000, 0);

        let golden = g.dma(self.gr_size as usize)?;
        for o in (0..self.gr_size).step_by(4) {
            golden.wr32(o as usize, g.vrd(data + CB_RESERVED + u64::from(o)));
        }
        g.vwr(inst + 0x210, 0);
        g.vwr(inst + 0x214, 0);
        vmm.clear(g, VA_GOLDEN_SCRATCH, len)?;
        vmm.invalidate(g)?;
        g.vfree(data, len, 0x1000);
        self.golden = Some(golden);
        p.log(format_args!("GR: golden context saved ({:#x} bytes, {} mmio pairs)", self.gr_size, self.mmio_nr));
        Ok(())
    }

    fn floorsweep<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>) {
        for (s, &(gi, t)) in self.sm[..self.sm_nr as usize].iter().enumerate() {
            let s = s as u32;
            g.wr(tpc(gi, t, 0x698), s);
            g.wr(gpc(gi, 0xc10 + t * 4), s);
            g.wr(tpc(gi, t, 0x088), s);
        }
        for i in 0..4u32 {
            let mut d = 0;
            for j in 0..8u32 {
                let gi = (i * 8 + j) as usize;
                if gi < self.gpc_nr as usize {
                    d |= self.tpc_nr[gi] << (j * 4);
                }
            }
            g.wr(0x405870 + i * 4, d);
            g.wr(0x406028 + i * 4, d);
        }
        // gf117 rop mapping
        let mut data = [0u32; 6];
        for i in 0..32usize {
            data[i / 6] |= (u32::from(self.tile[i]) & 7) << ((i % 6) * 5);
        }
        let mut ntpcv = self.tpc_total;
        let mut shift = 0;
        while ntpcv & 0x10 == 0 {
            ntpcv <<= 1;
            shift += 1;
        }
        let d0 = (ntpcv << 16) | (shift << 21) | ((32 % ntpcv) << 24);
        let mut d1 = 0;
        for i in 1..7u32 {
            d1 |= ((1 << (i + 5)) % ntpcv) << ((i - 1) * 5);
        }
        let hdr = (self.tpc_total << 8) | self.row_off;
        g.wr(0x418bb8, hdr);
        for (i, v) in data.iter().enumerate() {
            g.wr(0x418b08 + 4 * i as u32, *v);
        }
        g.wr(0x41bfd0, hdr | d0);
        g.wr(0x41bfe4, d1);
        for (i, v) in data.iter().enumerate() {
            g.wr(0x41bf00 + 4 * i as u32, *v);
        }
        g.wr(0x4078bc, hdr);
        for (i, v) in data.iter().enumerate() {
            g.wr(0x40780c + 4 * i as u32, *v);
        }
        // gm200 dist skip table: no disabled TPCs
        for i in 0..8 {
            g.wr(0x4064d0 + i * 4, 0);
        }
        g.wr(0x406500, 0);
        g.wr(0x405b00, (self.tpc_total << 8) | self.gpc_nr);
        let mut m = 0;
        for gi in 0..self.gpc_nr {
            m |= ((1 << self.tpc_nr[gi as usize]) - 1) << (gi * FUNC_TPC_NR);
        }
        g.wr(0x4041c4, m);
        // gp100 smid config
        let mut dist = [0u32; 8];
        let mut gpcs = [0u32; 16];
        for (s, &(gi, t)) in self.sm[..self.sm_nr as usize].iter().enumerate() {
            dist[s / 4] |= ((gi << 4) | t) << ((s % 4) * 8);
            gpcs[(gi + FUNC_GPC_NR * (t / 4)) as usize] |= (s as u32) << ((t % 4) * 8);
        }
        for i in 0..self.tpc_total.div_ceil(4) {
            g.wr(0x405b60 + i * 4, dist[i as usize]);
        }
        for (i, v) in gpcs.iter().enumerate() {
            g.wr(0x405ba0 + 4 * i as u32, *v);
        }
    }

    /// Generates the golden context once, on a scratch address space.
    pub fn prepare_golden<P: Platform + ?Sized, F: Firmware + ?Sized>(&mut self, g: &mut Gpu<'_, P>, fwr: &F) -> Result<()> {
        let vmm = Vmm::new(g, false)?;
        let inst = g.valloc(0x1000, 0x1000)?;
        vmm.join(g, inst, 1 << 49);
        self.map_buffers(g, &vmm)?;
        self.golden(g, &vmm, inst, fwr)
    }

    /// Context image + mmio list for one channel; writes inst+0x210/0x214.
    /// Returns the VRAM it allocated (mmio list, context image) for freeing.
    pub fn channel_ctx<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, vmm: &Vmm, inst: u64, mmio_va: u64, ctx_va: u64) -> Result<(u64, u64)> {
        self.golden.ok_or(GpuError::Gr("no golden context", 0))?;
        let len = u64::from(self.gr_size).next_multiple_of(0x1000);
        let mmio = g.valloc(0x1000, 0x1000)?;
        let ctx = match g.valloc(len, 0x1000) {
            Ok(ctx) => ctx,
            Err(e) => { g.vfree(mmio, 0x1000, 0x1000); return Err(e); }
        };
        self.channel_ctx_into(g, vmm, inst, mmio_va, ctx_va, mmio, ctx)?;
        Ok((mmio, ctx))
    }

    /// Caller owns both buffers even if a partial mapping or invalidate fails.
    pub fn channel_ctx_into<P: Platform + ?Sized>(&self, g: &mut Gpu<'_, P>, vmm: &Vmm, inst: u64, mmio_va: u64, ctx_va: u64, mmio: u64, ctx: u64) -> Result<()> {
        let golden = self.golden.ok_or(GpuError::Gr("no golden context", 0))?;
        for (i, (a, d)) in self.mmio[..self.mmio_nr].iter().enumerate() {
            g.vwr(mmio + 8 * i as u64, *a);
            g.vwr(mmio + 8 * i as u64 + 4, *d);
        }
        vmm.map_flags(g, mmio_va, mmio, 0x1000, false, true)?;
        let len = u64::from(self.gr_size).next_multiple_of(0x1000);
        for o in (0..self.gr_size).step_by(4) {
            g.vwr(ctx + u64::from(o), golden.rd32(o as usize));
        }
        for (o, v) in [
            (0x10, self.mmio_nr as u32),
            (0x14, mmio_va as u32),
            (0x18, (mmio_va >> 32) as u32),
            (0x1c, 1),
            (0x20, 0),
            (0x28, 0),
            (0x2c, 0),
            (0xf4, 0),
            (0xf8, 0),
        ] {
            g.vwr(ctx + o, v);
        }
        vmm.map_flags(g, ctx_va, ctx, len, false, true)?;
        g.vwr(inst + 0x210, ctx_va as u32 | 4);
        g.vwr(inst + 0x214, (ctx_va >> 32) as u32);
        Ok(())
    }

    pub fn dump<P: Platform + ?Sized>(&self, g: &Gpu<'_, P>) {
        let p = g.p;
        p.log(format_args!(
            "GR: intr {:#x} trap {:#x} status {:#x} busy {:#x} fecs 0x409800 {:#x} cpuctl {:#x} mbox {:#x}/{:#x} gpccs cpuctl {:#x} sked {:#x} ctx {:#x}",
            g.rd(0x400100),
            g.rd(0x400108),
            g.rd(0x400700),
            g.rd(0x40060c),
            g.rd(0x409800),
            g.rd(0x409100),
            g.rd(0x409040),
            g.rd(0x409044),
            g.rd(0x41a100),
            g.rd(0x407020),
            g.rd(0x409b00)
        ));
        p.log(format_args!(
            "GR: trapped mthd {:#x} data {:#x}, data err {:#x}, fecs intr {:#x}, gpc trap {:#x}",
            g.rd(0x400704),
            g.rd(0x400708),
            g.rd(0x400110),
            g.rd(0x409c18),
            g.rd(gpc(0, 0x2c90))
        ));
        for t in 0..self.tpc_nr[0] {
            p.log(format_args!(
                "GR: TPC{t}: trap {:#x} warp esr {:#x} global esr {:#x}",
                g.rd(tpc(0, t, 0x508)),
                g.rd(tpc(0, t, 0x648)),
                g.rd(tpc(0, t, 0x650))
            ));
        }
    }
}

// ---------------------------------------------------------------- compute

/// QMD v02_01 field setter (NAK qmd.rs).
fn qmd_set(q: &mut [u32; 64], hi: u32, lo: u32, v: u64) {
    for b in lo..=hi {
        let bit = ((v >> (b - lo)) & 1) as u32;
        let (w, s) = ((b / 32) as usize, b % 32);
        q[w] = (q[w] & !(1 << s)) | (bit << s);
    }
}

pub struct Launch {
    pub program_offset: u32,
    pub grid: (u32, u32, u32),
    pub block: (u32, u32, u32),
    pub regs: u32,
    pub cb0_va: u64,
    pub cb0_size: u32,
    pub shared: u32,
}

pub fn qmd(l: &Launch) -> [u32; 64] {
    let mut q = [0u32; 64];
    qmd_set(&mut q, 134, 134, 1);
    qmd_set(&mut q, 189, 189, 1);
    qmd_set(&mut q, 190, 190, 1);
    qmd_set(&mut q, 191, 191, 1);
    qmd_set(&mut q, 287, 256, l.program_offset.into());
    qmd_set(&mut q, 366, 366, 1);
    qmd_set(&mut q, 369, 368, 1);
    qmd_set(&mut q, 378, 378, 1);
    qmd_set(&mut q, 415, 384, l.grid.0.into());
    qmd_set(&mut q, 431, 416, l.grid.1.into());
    qmd_set(&mut q, 463, 448, l.grid.2.into());
    qmd_set(&mut q, 561, 544, u64::from(l.shared.next_multiple_of(0x100)));
    qmd_set(&mut q, 579, 576, 1);
    qmd_set(&mut q, 583, 580, 2);
    qmd_set(&mut q, 607, 592, l.block.0.into());
    qmd_set(&mut q, 623, 608, l.block.1.into());
    qmd_set(&mut q, 639, 624, l.block.2.into());
    qmd_set(&mut q, 640, 640, 1);
    qmd_set(&mut q, 991, 984, l.regs.into());
    qmd_set(&mut q, 1055, 1024, l.cb0_va & 0xffff_ffff);
    qmd_set(&mut q, 1072, 1056, l.cb0_va >> 32);
    qmd_set(&mut q, 1087, 1075, u64::from(l.cb0_size >> 4));
    q
}

/// Variant A (spec §8.2): out[tid] = c0[8] + tid, block (32,1,1), 5 GPRs.
pub const SHADER_A: [u32; 24] = [
    0xfde0070f, 0x001fbc01, 0x02170000, 0xf0c80000, 0x00070002, 0x4c980780, 0x00170003, 0x4c980780,
    0xfde007ef, 0x001fbc00, 0x00270002, 0x5c188100, 0x0ff70303, 0x5c100800, 0x00270004, 0x4c100000,
    0xfde000ef, 0x001fbc01, 0x00070204, 0xeedc2000, 0x0007000f, 0xe3000000, 0xff87000f, 0xe2400fff,
];

/// Variant B (spec §8.3): *(u32*)c0[0] = 0x12345678.
pub const SHADER_B: [u32; 16] = [
    0xfde007ef, 0x001fbc00, 0x00070002, 0x4c980780, 0x00170003, 0x4c980780, 0x6787f004, 0x01012345,
    0xfde000ef, 0x001fbc01, 0x00070204, 0xeedc2000, 0x0007000f, 0xe3000000, 0xff87000f, 0xe2400fff,
];

#[derive(Clone, Copy, Debug, Default)]
pub struct ComputeTest {
    pub semaphore_ok: bool,
    pub threads: u32,
    pub mismatches: u32,
    pub first: u32,
}

impl<'a, P: Platform + ?Sized> Gpu<'a, P> {
    /// Creates a GR channel, generates the golden context if needed, and runs
    /// `shader` once with cbuf0 = {out_va, base}.
    pub fn compute_test(&mut self, core: &Core, gr: &mut Gr, fwr: &dyn Firmware, shader: &[u32], threads: u32, regs: u32) -> Result<(ComputeTest, Channel)> {
        const PB_VA: u64 = 0x20_0000;
        const GPFIFO_VA: u64 = 0x21_0000;
        const SEM_VA: u64 = 0x30_0000;
        const CODE_VA: u64 = 0x40_0000;
        const CB_VA: u64 = 0x50_0000;
        const QMD_VA: u64 = 0x60_0000;
        const OUT_VA: u64 = 0x70_0000;
        const BASE: u32 = 0xcafe_0000;

        let vmm = Vmm::new(self, false)?;
        let inst = self.valloc(0x1000, 0x1000)?;
        vmm.join(self, inst, 1 << 49);
        gr.map_buffers(self, &vmm)?;
        if gr.golden.is_none() {
            gr.golden(self, &vmm, inst, fwr)?;
        }
        gr.channel_ctx(self, &vmm, inst, VA_MMIO, VA_CTX)?;

        let code = self.dma(0x2000)?;
        for (i, w) in shader.iter().enumerate() {
            code.wr32(i * 4, *w);
        }
        let cb = self.dma(0x1000)?;
        cb.wr32(0, OUT_VA as u32);
        cb.wr32(4, (OUT_VA >> 32) as u32);
        cb.wr32(8, BASE);
        let qmdb = self.dma(0x1000)?;
        let q = qmd(&Launch { program_offset: 0, grid: (1, 1, 1), block: (threads, 1, 1), regs, cb0_va: CB_VA, cb0_size: 0x100, shared: 0 });
        for (i, w) in q.iter().enumerate() {
            qmdb.wr32(i * 4, *w);
        }
        let out = self.dma(0x1000)?;
        out.fill(0xee);
        let sem = self.dma(0x1000)?;
        let pb = self.dma(0x1000)?;
        for (va, b) in [(CODE_VA, &code), (CB_VA, &cb), (QMD_VA, &qmdb), (OUT_VA, &out), (SEM_VA, &sem), (PB_VA, &pb)] {
            vmm.map(self, va, b.iova, b.size as u64, true)?;
        }

        let mut ch = self.channel_with_inst(core, 0, gr.runlist, vmm, inst, GPFIFO_VA)?;

        const PAYLOAD: u32 = 0x600d_f00d;
        let mut words = [0u32; 64];
        let mut push = Push::new(&mut words);
        push.mthd(1, 0x0000, &[0xc1c0])
            .mthd(1, 0x1608, &[(CODE_VA >> 32) as u32, CODE_VA as u32])
            .mthd(1, 0x077c, &[0xff00_0000])
            .mthd(1, 0x0214, &[0xfe00_0000])
            .imm(1, 0x1698, 0x1011)
            .mthd(1, 0x02b4, &[(QMD_VA >> 8) as u32])
            .imm(1, 0x02bc, 0x3)
            .imm(1, 0x0110, 0)
            .imm(1, 0x021c, 0x14)
            .mthd(1, 0x1b00, &[(SEM_VA >> 32) as u32, SEM_VA as u32, PAYLOAD, 0x1000_0000]);
        let ndw = push.len() as u32;
        for (i, w) in push.words().iter().enumerate() {
            pb.wr32(i * 4, *w);
        }
        let t0 = self.rd(crate::regs::PTIMER_TIME_0);
        self.submit(&mut ch, PB_VA, ndw)?;
        let done = crate::gpu::wait(self.p, "compute semaphore", 2000, || sem.rd32(0) == PAYLOAD);
        let elapsed = self.rd(crate::regs::PTIMER_TIME_0).wrapping_sub(t0);
        self.p.log(format_args!("compute: submit-to-semaphore PTIMER delta {elapsed} ns"));
        let stat = self.fifo_intr();
        let mut r = ComputeTest { semaphore_ok: done.is_ok(), threads, ..Default::default() };
        r.first = out.rd32(0);
        let single = shader.len() == SHADER_B.len();
        for i in 0..threads {
            let want = if single { if i == 0 { 0x1234_5678 } else { 0xeeee_eeee } } else { BASE + i };
            if out.rd32(i as usize * 4) != want {
                r.mismatches += 1;
            }
        }
        self.p.log(format_args!(
            "compute: semaphore {} ({:#x}), GP_GET {}, out[0..4] {:#x} {:#x} {:#x} {:#x}, {} mismatches, PFIFO {stat:#x}",
            if r.semaphore_ok { "released" } else { "NOT released" },
            sem.rd32(0),
            self.gp_get(&ch),
            out.rd32(0),
            out.rd32(4),
            out.rd32(8),
            out.rd32(12),
            r.mismatches
        ));
        if !r.semaphore_ok || r.mismatches != 0 {
            gr.dump(self);
            self.dump_hang(core, &ch);
        }
        Ok((r, ch))
    }
}
