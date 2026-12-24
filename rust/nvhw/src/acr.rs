//! ACR secure boot on GP108: build the WPR image of the LS falcons (FECS,
//! GPCCS, SEC2), run the HS "load" ucode on SEC2, verify the WPR registers.
//! docs/spec/gp108-acr-gr-compute.md §3-§4 (nouveau subdev/acr/{gm200,gp102,gp108}.c).

use crate::falcon::Falcon;
use crate::fw::{self, Bl, Firmware, Hs, LsLayout};
use crate::gpu::{GpuError, Gpu, Result, Vmm};
use crate::platform::{DmaBuf, Platform};
use crate::top::Kind;

pub const FALCON_FECS: u32 = 2;
pub const FALCON_GPCCS: u32 = 3;
pub const FALCON_SEC2: u32 = 7;
pub const FALCON_PMU: u32 = 0;

#[derive(Clone, Copy, Debug)]
pub struct Sec2Info {
    pub base: u32,
    pub pmc_bit: u32,
}

#[derive(Clone, Copy, Debug)]
pub struct AcrResult {
    pub wpr_start: u64,
    pub wpr_end: u64,
    pub mbox0: u32,
    pub sec2: Sec2Info,
    shadow: u64,
    image: DmaBuf,
    scratch: DmaBuf,
    inst: u64,
}

#[derive(Clone, Copy)]
struct Lsf {
    lay: LsLayout,
    lsb: u32,
    img: u32,
    bld: u32,
    flags: u32,
}

const WPR_HDR: u32 = 0x18;
const LSB_HDR: u32 = 0xf0;
const BLD_SIZE: u32 = 0x100;

fn put32(b: &mut [u8], o: usize, v: u32) {
    b[o..o + 4].copy_from_slice(&v.to_le_bytes());
}

/// flcn_bl_dmem_desc_v2 (0x54 bytes).
fn bl_desc_v2(ctx_dma: u32, code: u64, nsec_off: u32, nsec_size: u32, entry: u32, data: u64, data_size: u32, argc: u32, argv: u32) -> [u8; 0x54] {
    let mut d = [0u8; 0x54];
    put32(&mut d, 0x20, ctx_dma);
    put32(&mut d, 0x24, code as u32);
    put32(&mut d, 0x28, (code >> 32) as u32);
    put32(&mut d, 0x2c, nsec_off);
    put32(&mut d, 0x30, nsec_size);
    put32(&mut d, 0x3c, entry);
    put32(&mut d, 0x40, data as u32);
    put32(&mut d, 0x44, (data >> 32) as u32);
    put32(&mut d, 0x48, data_size);
    put32(&mut d, 0x4c, argc);
    put32(&mut d, 0x50, argv);
    d
}

fn pmu_layout(desc: &[u8], image_len: usize, sig: &[u8]) -> Result<LsLayout> {
    // shortcut: pinned to the trace-matched 580.178.04 GP108 firmware, re-derive before accepting another image.
    let fields = [(0x54, 0xff), (0x58, 0x5e00), (0x60, 0x100), (0x64, 0x49400),
        (0x6c, 0), (0x74, 0), (0x78, 0x3880), (0x7c, 0x31200), (0x80, 0x2a10)];
    if image_len != 0x49500 || sig.len() != 0xc0 || fw::u32_at(sig, 0x48) != Some(FALCON_PMU)
        || fields.iter().any(|&(o, v)| fw::u32_at(desc, o) != Some(v)) {
        return Err(GpuError::Acr("PMU probe firmware layout", image_len as u32));
    }
    Ok(LsLayout::from_desc(FALCON_PMU, desc, image_len)?)
}

pub fn sec2_info<P: Platform + ?Sized>(g: &Gpu<'_, P>) -> Result<Sec2Info> {
    let e = g.top.find(Kind::Sec2).ok_or(GpuError::NoEngine("SEC2"))?;
    Ok(Sec2Info { base: e.addr, pmc_bit: 1 << e.reset.ok_or(GpuError::NoEngine("SEC2 reset"))? })
}

/// Runs ACR "load" on SEC2. On success the WPR holds verified FECS/GPCCS/SEC2
/// images and SEC2 is halted with its LS bootloader in place.
pub fn acr_load<P: Platform + ?Sized, F: Firmware + ?Sized>(g: &mut Gpu<'_, P>, fwr: &F) -> Result<AcrResult> {
    load(g, fwr, false, false, None)
}

/// VFIO startup experiment: matched 580 ACR prepares PMU's LS bootloader, halted.
pub fn acr_prepare_pmu<P: Platform + ?Sized, F: Firmware + ?Sized>(g: &mut Gpu<'_, P>, fwr: &F) -> Result<AcrResult> {
    load(g, fwr, true, true, None)
}

/// Previous signed unload must have succeeded; its mappings/VRAM remain intact.
pub(crate) fn acr_prepare_pmu_reuse<P: Platform + ?Sized>(g: &mut Gpu<'_, P>, fwr: &dyn Firmware, previous: &AcrResult) -> Result<AcrResult> {
    load(g, fwr, true, true, Some(previous))
}

pub(crate) fn acr_unload_reuse<P: Platform + ?Sized>(g: &mut Gpu<'_, P>, fwr: &dyn Firmware, previous: &AcrResult) -> Result<()> {
    unload(g, fwr, Some(previous))
}

fn unload<P: Platform + ?Sized, F: Firmware + ?Sized>(g: &mut Gpu<'_, P>, fwr: &F, previous: Option<&AcrResult>) -> Result<()> {
    let hs = Hs::parse(fwr.need("acr/ucode_unload.bin")?, "acr unload")?;
    let bl = Bl::parse(fwr.need("acr/unload_bl.bin")?, "acr unload bl")?;
    let p = g.p;
    let flcn = Falcon::new(p, crate::falcon::PMU_BASE);
    p.log(format_args!("ACR: PMU before unload reset ctl {:#x} itfen {:#x} reset {:#x} bind {:#x} inst {:#x}",
        flcn.rd(0x100), flcn.rd(0x048), flcn.rd(0x3c0), flcn.rd(0x0dc), flcn.rd(0x480)));
    flcn.reset(p)?;
    // A running 580 LS PMU must acknowledge its unload RPC before reset is writable.
    if flcn.rd(0x100) & 0x40 != 0 {
        return Err(GpuError::Acr("PMU reset still protected", flcn.rd(0x100)));
    }
    p.log(format_args!("ACR: PMU after unload reset ctl {:#x} itfen {:#x} reset {:#x} bind {:#x} inst {:#x} debug {:#x}",
        flcn.rd(0x100), flcn.rd(0x048), flcn.rd(0x3c0), flcn.rd(0x0dc), flcn.rd(0x480), flcn.rd(0xc08)));
    let hw = flcn.hwcfg();
    if bl.code.len() > hw.imem_bytes as usize || 0x54 > hw.dmem_bytes {
        return Err(GpuError::Acr("HS unload bootloader bounds", bl.code.len() as u32));
    }
    let himg = if let Some(old) = previous {
        if old.image.size < hs.image.len() { return Err(GpuError::Acr("HS reuse image size", hs.image.len() as u32)); }
        old.image
    } else { g.dma(hs.image.len())? };
    let image = unsafe { core::slice::from_raw_parts_mut(himg.cpu, hs.image.len()) };
    image.copy_from_slice(hs.image);
    let debug = flcn.rd(0xc08) & 0x0010_0000 != 0;
    let sig = if debug { hs.sig_dbg } else { hs.sig_prod };
    image[hs.patch_loc as usize..hs.patch_loc as usize + sig.len()].copy_from_slice(sig);
    const FW_VA: u64 = 0x10_0000;
    let inst = if let Some(old) = previous { old.inst } else {
        let vmm = Vmm::new(g, false)?;
        let inst = g.valloc(0x1000, 0x1000)?;
        vmm.join(g, inst, 1 << 49);
        vmm.map(g, FW_VA, himg.iova, himg.size as u64, true)?;
        inst
    };
    if let Err(e) = flcn.bind_inst(p, inst) {
        p.log(format_args!("ACR: PMU unload bind failed inst {inst:#x}/{:#x}, ctl {:#x} irq {:#x} fbif {:#x}/{:#x} exterr {:#x}/{:#x}",
            flcn.rd(0x480), flcn.rd(0x100), flcn.rd(0x008), flcn.rd(0xe00), flcn.rd(0xe04), flcn.rd(0x168), flcn.rd(0x16c)));
        return Err(e.into());
    }
    flcn.load_imem_tagged(hw.imem_bytes - fw::align(bl.code.len() as u32, 256), bl.start_tag, bl.code, false);
    let mut desc = bl_desc_v2(1, FW_VA, hs.nmem_base, hs.nmem_size, 0,
        FW_VA + u64::from(hs.dmem_base_img), hs.dmem_size, 0, 0);
    put32(&mut desc, 0x34, hs.imem_base_img);
    put32(&mut desc, 0x38, hs.imem_size);
    flcn.load_dmem(0, &desc);
    p.log(format_args!("ACR: PMU signed unload starting, {} signature", if debug { "debug" } else { "production" }));
    let (mbox0, mbox1) = match flcn.boot_hs(p, bl.start_tag << 8) {
        Ok(m) => m,
        Err(e) => { log_trace(g, &flcn); return Err(e.into()); }
    };
    flcn.mask(0x004, 0x10, 0x10);
    p.log(format_args!("ACR: PMU unload mailbox {mbox0:#x}/{mbox1:#x}"));
    if mbox0 != 0x1d { log_trace(g, &flcn); return Err(GpuError::Acr("HS unload mailbox0", mbox0)); }
    Ok(())
}

fn load<P: Platform + ?Sized, F: Firmware + ?Sized>(g: &mut Gpu<'_, P>, fwr: &F, pmu_probe: bool, pmu_prepare: bool, previous: Option<&AcrResult>) -> Result<AcrResult> {
    let p = g.p;
    let sec2 = sec2_info(g)?;

    // ---- LS images
    let fecs_bl = fwr.need("gr/fecs_bl.bin")?;
    let fecs_inst = fwr.need("gr/fecs_inst.bin")?;
    let fecs_data = fwr.need("gr/fecs_data.bin")?;
    let gpccs_bl = fwr.need("gr/gpccs_bl.bin")?;
    let gpccs_inst = fwr.need("gr/gpccs_inst.bin")?;
    let gpccs_data = fwr.need("gr/gpccs_data.bin")?;
    // The public SEC2 signature requires PMU >= 4; 580's PMU is version 2.
    let sec2_img = fwr.need(if pmu_probe { "pmu/sec2-image.bin" } else { "sec2/image.bin" })?;
    let pmu_img = if pmu_probe { fwr.need("pmu/image.bin")? } else { &[] };
    let sigs = [fwr.need("gr/fecs_sig.bin")?, fwr.need("gr/gpccs_sig.bin")?,
        fwr.need(if pmu_probe { "pmu/sec2-sig.bin" } else { "sec2/sig.bin" })?,
        if pmu_probe { fwr.need("pmu/sig.bin")? } else { &[] }];
    let sigs = &sigs[..if pmu_probe { 4 } else { 3 }];
    for s in sigs {
        if s.len() != 0xc0 {
            return Err(GpuError::Acr("signature size", s.len() as u32));
        }
    }
    let mut lsf = [
        Lsf { lay: LsLayout::from_bl_inst_data(FALCON_FECS, fecs_bl, fecs_inst, fecs_data)?, lsb: 0, img: 0, bld: 0, flags: 0 },
        Lsf { lay: LsLayout::from_bl_inst_data(FALCON_GPCCS, gpccs_bl, gpccs_inst, gpccs_data)?, lsb: 0, img: 0, bld: 0, flags: 0x8 },
        Lsf { lay: LsLayout::from_desc(FALCON_SEC2,
            fwr.need(if pmu_probe { "pmu/sec2-desc.bin" } else { "sec2/desc.bin" })?, sec2_img.len())?, lsb: 0, img: 0, bld: 0, flags: 0 },
        Lsf { lay: if pmu_probe { pmu_layout(fwr.need("pmu/desc.bin")?, pmu_img.len(), sigs[3])? } else { LsLayout::default() },
            lsb: 0, img: 0, bld: 0, flags: 4 }, // DMACTL_REQ_CTX, as in NVIDIA's GP108 WPR
    ];
    let lsf = &mut lsf[..sigs.len()];

    // ---- layout (gp102_acr_wpr_layout)
    let mut wpr = fw::align(11 * WPR_HDR, 256) + 0x100;
    for l in lsf.iter_mut() {
        wpr = fw::align(wpr, 256);
        l.lsb = wpr;
        wpr += LSB_HDR;
        wpr = fw::align(wpr, 4096);
        l.img = wpr;
        wpr += l.lay.img_size;
        wpr = fw::align(wpr, 256);
        l.bld = wpr;
        wpr += BLD_SIZE;
    }
    let wpr_size = wpr;

    // ---- allocation: shadow half + WPR half
    let half = u64::from(fw::align(wpr_size, 0x40000));
    // at the top of VRAM like nouveau; ACR "load" fails (mailbox 0x25) with a low WPR
    let shadow = if let Some(old) = previous {
        if old.wpr_end.checked_sub(old.wpr_start) != Some(half) || old.wpr_start.checked_sub(old.shadow) != Some(half) {
            return Err(GpuError::Acr("WPR reuse layout changed", half as u32));
        }
        g.vzero(old.shadow, half);
        old.shadow
    } else { g.valloc_top(half * 2, 0x40000)? };
    let wpr_start = shadow + half;
    let wpr_end = wpr_start + half;
    let adjust = wpr_start;

    // ---- contents
    for (i, l) in lsf.iter().enumerate() {
        let h = shadow + i as u64 * u64::from(WPR_HDR);
        let lazy = u32::from(l.lay.falcon_id != FALCON_SEC2 && !(pmu_prepare && l.lay.falcon_id == FALCON_PMU));
        let ver = fw::u32_at(sigs[i], 0x50).unwrap_or(0);
        for (o, v) in [(0, l.lay.falcon_id), (4, l.lsb), (8, FALCON_SEC2), (12, lazy), (16, ver), (20, 1)] {
            g.vwr(h + o, v);
        }
        // lsb header: signature + tail
        let lsb = shadow + u64::from(l.lsb);
        g.vwrite(lsb, sigs[i]);
        let a = &l.lay;
        let tail = [
            l.img,
            a.ucode_size,
            a.data_size,
            a.bootloader_size,
            a.bootloader_imem_offset,
            l.bld,
            BLD_SIZE,
            a.app_start_offset + a.app_resident_code_offset,
            a.app_resident_code_size,
            a.app_start_offset + a.app_resident_data_offset,
            a.app_resident_data_size,
            l.flags,
        ];
        for (j, v) in tail.iter().enumerate() {
            g.vwr(lsb + 0xc0 + 4 * j as u64, *v);
        }
        // BL descriptor, already patched with the WPR address (gp102_acr_wpr_patch)
        let img = adjust + u64::from(l.img) + u64::from(a.app_start_offset);
        let d = if a.falcon_id == FALCON_PMU {
            bl_desc_v2(0, img, 0, a.app_resident_code_size, a.app_imem_entry,
                       img + u64::from(a.app_resident_data_offset), a.app_resident_data_size, 1, 0xffd0)
        } else if a.falcon_id == FALCON_SEC2 {
            bl_desc_v2(6, img, a.app_resident_code_offset, a.app_resident_code_size, a.app_imem_entry,
                       img + u64::from(a.app_resident_data_offset), a.app_resident_data_size, 1, 0x0100_0000)
        } else {
            bl_desc_v2(0, img + u64::from(a.app_resident_code_offset), 0, a.app_resident_code_size, 0,
                       img + u64::from(a.app_resident_data_offset), a.app_resident_data_size, 0, 0)
        };
        g.vwrite(shadow + u64::from(l.bld), &d);
    }
    g.vwr(shadow + lsf.len() as u64 * u64::from(WPR_HDR), 0xffff_ffff);

    // images (built in a DMA scratch buffer: no large stack arrays in the kernel)
    let scratch = if let Some(old) = previous { old.scratch } else { g.dma(0x8000)? };
    let buf = unsafe { core::slice::from_raw_parts_mut(scratch.cpu, scratch.size) };
    for (i, l) in lsf.iter().enumerate() {
        let dst = shadow + u64::from(l.img);
        match i {
            0 => {
                l.lay.build_bl_inst_data(fecs_bl, fecs_inst, fecs_data, buf)?;
                g.vwrite(dst, &buf[..l.lay.img_size as usize]);
            }
            1 => {
                l.lay.build_bl_inst_data(gpccs_bl, gpccs_inst, gpccs_data, buf)?;
                g.vwrite(dst, &buf[..l.lay.img_size as usize]);
            }
            2 => g.vwrite(dst, sec2_img),
            _ => g.vwrite(dst, pmu_img),
        }
    }
    p.log(format_args!(
        "ACR: WPR size {wpr_size:#x}, shadow {shadow:#x}, wpr {wpr_start:#x}..{wpr_end:#x}; lsb/img/bld FECS {:#x}/{:#x}/{:#x} GPCCS {:#x}/{:#x}/{:#x} SEC2 {:#x}/{:#x}/{:#x}",
        lsf[0].lsb, lsf[0].img, lsf[0].bld, lsf[1].lsb, lsf[1].img, lsf[1].bld, lsf[2].lsb, lsf[2].img, lsf[2].bld
    ));
    if pmu_probe {
        p.log(format_args!("ACR: PMU probe lazy={} lsb/img/bld {:#x}/{:#x}/{:#x}", u32::from(!pmu_prepare), lsf[3].lsb, lsf[3].img, lsf[3].bld));
    }

    // ---- HS image
    let hs = Hs::parse(fwr.need(if pmu_prepare { "pmu/acr-load.bin" } else { "acr/ucode_load.bin" })?, "acr load")?;
    let bl = Bl::parse(fwr.need("acr/bl.bin")?, "acr bl")?;
    let himg = if let Some(old) = previous {
        if old.image.size < hs.image.len() { return Err(GpuError::Acr("HS reuse image size", hs.image.len() as u32)); }
        old.image
    } else { g.dma(hs.image.len())? };
    unsafe { core::ptr::copy_nonoverlapping(hs.image.as_ptr(), himg.cpu, hs.image.len()) };

    let flcn = Falcon::new(p, sec2.base);
    flcn.reset_with_pmc(p, sec2.pmc_bit)?;
    let debug = flcn.rd(0x408) & 0x0010_0000 != 0;
    let sig = if debug { hs.sig_dbg } else { hs.sig_prod };
    unsafe { core::ptr::copy_nonoverlapping(sig.as_ptr(), himg.cpu.add(hs.patch_loc as usize), sig.len()) };

    // flcn_acr_desc_v1 at dmem_base_img (gp102_acr_load_setup)
    let d = hs.dmem_base_img as usize;
    for (o, v) in [
        (0x210, 1u32),
        (0x21c, 2),
        (0x220, (wpr_start >> 8) as u32),
        (0x224, (wpr_end >> 8) as u32),
        (0x228, 1),
        (0x22c, if pmu_prepare { 0xc } else { 0xf }),
        (0x230, 0xc),
        (0x234, 0x2),
        (0x238, (shadow >> 8) as u32),
    ] {
        himg.wr32(d + o, v);
    }

    // ACR instance block + VMM with the HS image mapped
    const FW_VA: u64 = 0x10_0000;
    let inst = if let Some(old) = previous { old.inst } else {
        let vmm = Vmm::new(g, false)?;
        let inst = g.valloc(0x1000, 0x1000)?;
        vmm.join(g, inst, 1 << 49);
        vmm.map(g, FW_VA, himg.iova, himg.size as u64, true)?;
        inst
    };

    flcn.reset_with_pmc(p, sec2.pmc_bit)?;
    flcn.bind_inst(p, inst)?;
    let hw = flcn.hwcfg();
    flcn.load_imem_tagged(hw.imem_bytes - fw::align(bl.code.len() as u32, 256), bl.start_tag, bl.code, false);
    let desc = bl_desc_v2(1, FW_VA + u64::from(hs.nmem_base), 0, hs.nmem_size, 0, FW_VA + u64::from(hs.dmem_base_img), hs.dmem_size, 0, 0);
    let mut desc = desc;
    put32(&mut desc, 0x34, hs.imem_base_img);
    put32(&mut desc, 0x38, hs.imem_size);
    flcn.load_dmem(0, &desc);

    p.log(format_args!(
        "ACR: SEC2 @{:#x} v{} imem {:#x}, {} signature, booting HS at {:#x}",
        sec2.base,
        hw.version,
        hw.imem_bytes,
        if debug { "debug" } else { "production" },
        bl.start_tag << 8
    ));
    let (mbox0, mbox1) = match flcn.boot_hs(p, bl.start_tag << 8) {
        Ok(m) => m,
        Err(e) => {
            log_trace(g, &flcn);
            return Err(e.into());
        }
    };
    flcn.mask(0x004, 0x10, 0x10);
    if mbox0 != 0 {
        log_trace(g, &flcn);
        for (name, base) in [("shadow", shadow), ("wpr", wpr_start)] {
            let mut st = [0u32; 4];
            for (i, s) in st[..lsf.len()].iter_mut().enumerate() {
                *s = g.vrd(base + i as u64 * u64::from(WPR_HDR) + 20);
            }
            g.p.log(format_args!("ACR: {name} header status FECS/GPCCS/SEC2/PMU {:x?}, first word {:#x}", &st[..lsf.len()], g.vrd(base)));
        }
        g.wr(0x100cd4, 2);
        let a = g.rd(0x100cd4);
        g.wr(0x100cd4, 3);
        let b = g.rd(0x100cd4);
        g.p.log(format_args!("ACR: 0x100cd4 start {a:#x} end {b:#x}; mmu_memory_range? 0x100ce0 {:#x}; desc readback region0 start {:#x}",
            g.rd(0x100ce0), himg.rd32(hs.dmem_base_img as usize + 0x220)));
        return Err(GpuError::Acr("HS load mailbox0", mbox0));
    }

    // gm200_acr_wpr_check
    g.wr(0x100cd4, 2);
    let start = u64::from(g.rd(0x100cd4) & 0xffff_ff00) << 8;
    g.wr(0x100cd4, 3);
    let limit = (u64::from(g.rd(0x100cd4) & 0xffff_ff00) << 8) + 0x20000;
    p.log(format_args!("ACR: HS done, mbox0 {mbox0:#x} mbox1 {mbox1:#x}; WPR regs {start:#x}..{limit:#x}"));
    if start != wpr_start || limit != wpr_end {
        return Err(GpuError::Acr("WPR registers", start as u32));
    }
    if pmu_probe {
        // CPU/PRAMIN reads of locked WPR generate a PRIV_VIOLATION fault.
        p.log(format_args!("ACR: PMU probe HS accepted; locked WPR not read; PMU not started"));
    }
    Ok(AcrResult { wpr_start, wpr_end, mbox0, sec2, shadow, image: himg, scratch, inst })
}

fn log_trace<P: Platform + ?Sized>(g: &Gpu<'_, P>, f: &Falcon<'_, P>) {
    let mut pcs = [0u32; 8];
    let n = f.trace_pc(&mut pcs);
    g.p.log(format_args!(
        "falcon: cpuctl {:#x} mbox0 {:#x} mbox1 {:#x} irqstat {:#x} tracepc {:x?}",
        f.rd(0x100),
        f.rd(0x040),
        f.rd(0x044),
        f.rd(0x008),
        &pcs[..n]
    ));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pmu_probe_rejects_truncated_and_incompatible_layouts() {
        let mut desc = [0u8; 0x84];
        let sig = [0u8; 0xc0];
        for (o, v) in [(0x54, 0xff), (0x58, 0x5e00), (0x60, 0x100), (0x64, 0x49400),
            (0x78, 0x3880), (0x7c, 0x31200), (0x80, 0x2a10)] {
            put32(&mut desc, o, v);
        }
        let lay = pmu_layout(&desc, 0x49500, &sig).unwrap();
        // These are the independent LSB sizes observed in NVIDIA's MMIO trace.
        assert_eq!((lay.ucode_size, lay.data_size), (0x31300, 0x18200));
        assert!(pmu_layout(&desc[..0x80], 0x49500, &sig).is_err());
        assert!(pmu_layout(&desc, 0x49400, &sig).is_err());
        assert!(pmu_layout(&desc, 0x49500, &sig[..0x48]).is_err());
        put32(&mut desc, 0x64, 0);
        assert!(pmu_layout(&desc, 0x49500, &sig).is_err());
    }
}
