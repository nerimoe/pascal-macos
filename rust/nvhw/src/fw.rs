//! NVIDIA firmware container formats used on GP108 (nouveau `include/nvfw`,
//! `falcon/fw.c`, `subdev/acr/lsfw.c`, `engine/gr/gk20a.c`). See
//! docs/spec/gp108-acr-gr-compute.md §2.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FwError {
    Missing(&'static str),
    Short(&'static str),
    BadMagic(&'static str, u32),
    Bad(&'static str),
}

pub type Result<T> = core::result::Result<T, FwError>;

pub fn u32_at(b: &[u8], o: usize) -> Option<u32> {
    b.get(o..o.checked_add(4)?).map(|s| u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
}

fn r32(b: &[u8], o: usize, what: &'static str) -> Result<u32> {
    u32_at(b, o).ok_or(FwError::Short(what))
}

fn sub<'a>(b: &'a [u8], o: usize, n: usize, what: &'static str) -> Result<&'a [u8]> {
    b.get(o..o.checked_add(n).ok_or(FwError::Short(what))?).ok_or(FwError::Short(what))
}

pub fn align(v: u32, a: u32) -> u32 {
    v.next_multiple_of(a)
}

/// nvfw_bin_hdr
#[derive(Clone, Copy, Debug)]
pub struct BinHdr {
    pub magic: u32,
    pub header_offset: u32,
    pub data_offset: u32,
    pub data_size: u32,
}

impl BinHdr {
    pub fn parse(b: &[u8], what: &'static str) -> Result<Self> {
        let magic = r32(b, 0, what)?;
        if magic != 0x10de && magic != 0x3b1d_14f0 {
            return Err(FwError::BadMagic(what, magic));
        }
        Ok(Self { magic, header_offset: r32(b, 0xc, what)?, data_offset: r32(b, 0x10, what)?, data_size: r32(b, 0x14, what)? })
    }
}

/// A boot-loader file (nvfw_bl_desc at header_offset).
#[derive(Clone, Copy, Debug)]
pub struct Bl<'a> {
    pub start_tag: u32,
    pub code: &'a [u8],
}

impl<'a> Bl<'a> {
    pub fn parse(b: &'a [u8], what: &'static str) -> Result<Self> {
        let h = BinHdr::parse(b, what)?;
        let d = h.header_offset as usize;
        let start_tag = r32(b, d, what)?;
        let code_off = r32(b, d + 8, what)?;
        let code_size = r32(b, d + 12, what)?;
        let image = sub(b, h.data_offset as usize, h.data_size as usize, what)?;
        let code = sub(image, code_off as usize, code_size as usize, what)?;
        if code.is_empty() || start_tag > u32::MAX >> 8 { return Err(FwError::Bad(what)); }
        Ok(Self { start_tag, code })
    }
}

/// A high-secure ucode (nvkm_falcon_fw_ctor_hs).
#[derive(Clone, Copy, Debug)]
pub struct Hs<'a> {
    pub image: &'a [u8],
    pub sig_prod: &'a [u8],
    pub sig_dbg: &'a [u8],
    /// image offset that receives the signature
    pub patch_loc: u32,
    pub nmem_base: u32,
    pub nmem_size: u32,
    pub imem_base_img: u32,
    pub imem_size: u32,
    pub dmem_base_img: u32,
    pub dmem_size: u32,
}

impl<'a> Hs<'a> {
    pub fn parse(b: &'a [u8], what: &'static str) -> Result<Self> {
        let h = BinHdr::parse(b, what)?;
        let hs = h.header_offset as usize;
        let image = sub(b, h.data_offset as usize, h.data_size as usize, what)?;
        let sig_dbg_off = r32(b, hs, what)?;
        let sig_prod_off = r32(b, hs + 8, what)?;
        let sig_size = r32(b, hs + 0xc, what)?;
        let (loc, sig) = if h.magic == 0x10de {
            (r32(b, r32(b, hs + 0x10, what)? as usize, what)?, r32(b, r32(b, hs + 0x14, what)? as usize, what)?)
        } else {
            (r32(b, hs + 0x10, what)?, r32(b, hs + 0x14, what)?)
        };
        let lh = r32(b, hs + 0x18, what)? as usize;
        let num_apps = r32(b, lh + 0x10, what)? as usize;
        let parsed = Self {
            image,
            sig_prod: sub(b, sig_prod_off as usize + sig as usize, sig_size as usize, what)?,
            sig_dbg: sub(b, sig_dbg_off as usize + sig as usize, sig_size as usize, what)?,
            patch_loc: loc,
            nmem_base: r32(b, lh, what)?,
            nmem_size: r32(b, lh + 4, what)?,
            imem_base_img: r32(b, lh + 0x14, what)?,
            imem_size: r32(b, lh + 0x14 + 4 * num_apps, what)?,
            dmem_base_img: r32(b, lh + 8, what)?,
            dmem_size: r32(b, lh + 0xc, what)?,
        };
        // Both HS callers patch DMA memory through a raw pointer after parsing.
        if parsed.sig_prod.is_empty() { return Err(FwError::Bad(what)); }
        for (offset, size) in [(loc as usize, sig_size as usize),
            (parsed.nmem_base as usize, parsed.nmem_size as usize),
            (parsed.imem_base_img as usize, parsed.imem_size as usize),
            (parsed.dmem_base_img as usize, parsed.dmem_size as usize)] {
            sub(image, offset, size, what)?;
        }
        Ok(parsed)
    }
}

/// An LS (light-secure) falcon image as the WPR wants it (lsfw.c).
#[derive(Clone, Copy, Debug, Default)]
pub struct LsLayout {
    pub falcon_id: u32,
    pub bootloader_size: u32,
    pub bootloader_imem_offset: u32,
    pub app_start_offset: u32,
    pub app_size: u32,
    pub app_imem_entry: u32,
    pub app_resident_code_offset: u32,
    pub app_resident_code_size: u32,
    pub app_resident_data_offset: u32,
    pub app_resident_data_size: u32,
    pub ucode_size: u32,
    pub data_size: u32,
    pub img_size: u32,
}

impl LsLayout {
    fn finish(mut self) -> Self {
        self.ucode_size = align(self.app_resident_data_offset, 256) + self.bootloader_size;
        self.data_size = self.app_size + self.bootloader_size - self.ucode_size;
        self
    }

    /// FECS/GPCCS: image = BL ++ inst ++ data (nvkm_acr_lsfw_load_bl_inst_data_sig).
    pub fn from_bl_inst_data(falcon_id: u32, bl: &[u8], inst: &[u8], data: &[u8]) -> Result<Self> {
        let bh = BinHdr::parse(bl, "ls bl")?;
        let d = bh.header_offset as usize;
        let start_tag = r32(bl, d, "ls bl")?;
        let code_size = r32(bl, d + 12, "ls bl")?;
        let bls = align(code_size, 256);
        let code = align(inst.len() as u32, 256);
        let dat = align(data.len() as u32, 256);
        Ok(Self {
            falcon_id,
            bootloader_size: bls,
            bootloader_imem_offset: start_tag << 8,
            app_start_offset: bls,
            app_size: code + dat,
            app_imem_entry: 0,
            app_resident_code_offset: 0,
            app_resident_code_size: code,
            app_resident_data_offset: code,
            app_resident_data_size: dat,
            img_size: bls + code + dat,
            ..Default::default()
        }
        .finish())
    }

    /// Builds the FECS/GPCCS image into `out` (len >= img_size).
    pub fn build_bl_inst_data(&self, bl: &[u8], inst: &[u8], data: &[u8], out: &mut [u8]) -> Result<()> {
        let bh = BinHdr::parse(bl, "ls bl")?;
        out[..self.img_size as usize].fill(0);
        let bl_code = sub(bl, bh.data_offset as usize, (bl.len() - bh.data_offset as usize).min(self.bootloader_size as usize), "ls bl")?;
        out[..bl_code.len()].copy_from_slice(bl_code);
        let a = self.app_start_offset as usize;
        out[a..a + inst.len()].copy_from_slice(inst);
        let d = a + self.app_resident_code_size as usize;
        out[d..d + data.len()].copy_from_slice(data);
        Ok(())
    }

    /// SEC2: image.bin as-is, layout from nvfw_ls_desc v1 (lsfw_from_desc).
    pub fn from_desc(falcon_id: u32, desc: &[u8], image_len: usize) -> Result<Self> {
        let g = |o| r32(desc, o, "ls desc");
        Ok(Self {
            falcon_id,
            bootloader_size: align(g(0x54)?, 256),
            bootloader_imem_offset: g(0x58)?,
            app_start_offset: g(0x60)?,
            app_size: align(g(0x64)?, 256),
            app_imem_entry: g(0x6c)?,
            app_resident_code_offset: g(0x74)?,
            app_resident_code_size: g(0x78)?,
            app_resident_data_offset: g(0x7c)?,
            app_resident_data_size: g(0x80)?,
            img_size: image_len as u32,
            ..Default::default()
        }
        .finish())
    }
}

/// `{addr, data}` (AV) or `{addr, index, data}` (AIV) netlist entries.
pub fn av_list(b: &[u8]) -> impl Iterator<Item = (u32, u32)> + '_ {
    b.chunks_exact(8).map(|c| (u32_at(c, 0).unwrap(), u32_at(c, 4).unwrap()))
}

pub fn aiv_list(b: &[u8]) -> impl Iterator<Item = (u32, u32)> + '_ {
    b.chunks_exact(12).map(|c| (u32_at(c, 0).unwrap(), u32_at(c, 8).unwrap()))
}

/// Firmware files a GP108 bring-up needs, keyed by path under nvidia/gp108/.
pub trait Firmware {
    fn get(&self, path: &str) -> Option<&[u8]>;
    fn need(&self, path: &'static str) -> Result<&[u8]> {
        self.get(path).ok_or(FwError::Missing(path))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::string::String;
    use std::vec::Vec;

    struct Dir(String);
    impl Dir {
        fn read(&self, p: &str) -> Option<Vec<u8>> {
            std::fs::read(std::format!("{}/{}", self.0, p)).ok()
        }
    }

    fn hs_fixture() -> Vec<u8> {
        let mut b = std::vec![0u8; 0x300];
        for (o, v) in [(0, 0x3b1d_14f0u32), (0xc, 0x20), (0x10, 0x200), (0x14, 0x100),
            (0x20, 0xa0), (0x28, 0xb0), (0x2c, 16), (0x30, 0x80), (0x38, 0x60),
            (0x64, 0x20), (0x68, 0x60), (0x6c, 0x40), (0x70, 1), (0x74, 0x20), (0x78, 0x40)] {
            b[o..o + 4].copy_from_slice(&v.to_le_bytes());
        }
        b
    }

    #[test]
    fn hs_rejects_signature_and_segment_ranges_outside_image() {
        let good = hs_fixture();
        assert!(Hs::parse(&good, "fixture").is_ok());
        for (o, value) in [(0x30, 0xf1u32), (0x2c, 0), (0x28, u32::MAX),
            (0x34, u32::MAX), (0x60, 0xf0), (0x64, 0x101), (0x68, 0xc1),
            (0x6c, 0x101), (0x74, 0xc1), (0x78, 0x101), (0x70, u32::MAX)] {
            let mut b = good.clone();
            b[o..o + 4].copy_from_slice(&value.to_le_bytes());
            assert!(Hs::parse(&b, "fixture").is_err(), "accepted field {o:#x}={value:#x}");
        }
        assert_eq!(u32_at(&good, usize::MAX), None);
    }

    #[test]
    fn bootloader_rejects_code_outside_declared_image() {
        let mut b = std::vec![0u8; 0x100];
        for (o, v) in [(0, 0x10deu32), (0xc, 0x20), (0x10, 0x80), (0x14, 0x20),
            (0x20, 0xfd), (0x28, 0), (0x2c, 0x20)] {
            b[o..o + 4].copy_from_slice(&v.to_le_bytes());
        }
        assert!(Bl::parse(&b, "fixture").is_ok());
        b[0x2c..0x30].copy_from_slice(&0x24u32.to_le_bytes());
        assert!(Bl::parse(&b, "fixture").is_err());
        b[0x28..0x2c].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(Bl::parse(&b, "fixture").is_err());
    }

    /// Checks the parsed layouts against the values in the spec (§2.4, §2.5);
    /// runs only where `NVHW_FW` points at a decompressed nvidia/gp108 tree.
    #[test]
    fn gp108_firmware_layouts() {
        let Ok(root) = std::env::var("NVHW_FW") else { return };
        let d = Dir(root);
        let load = d.read("acr/ucode_load.bin").unwrap();
        let hs = Hs::parse(&load, "load").unwrap();
        assert_eq!((hs.image.len(), hs.patch_loc, hs.sig_prod.len()), (0x4100, 0x3820, 0x10));
        assert_eq!((hs.nmem_size, hs.imem_base_img, hs.imem_size, hs.dmem_base_img, hs.dmem_size), (0x100, 0x100, 0x2800, 0x2900, 0x1000));
        let bl = d.read("acr/bl.bin").unwrap();
        let b = Bl::parse(&bl, "bl").unwrap();
        assert_eq!((b.start_tag << 8, b.code.len()), (0xfd00, 0x200));
        for path in ["acr/ucode_unload.bin", "pmu/acr-load.bin"] {
            Hs::parse(&d.read(path).unwrap(), "hs").unwrap();
        }
        Bl::parse(&d.read("acr/unload_bl.bin").unwrap(), "unload bl").unwrap();

        let fecs = LsLayout::from_bl_inst_data(2, &d.read("gr/fecs_bl.bin").unwrap(), &d.read("gr/fecs_inst.bin").unwrap(), &d.read("gr/fecs_data.bin").unwrap()).unwrap();
        assert_eq!((fecs.img_size, fecs.ucode_size, fecs.data_size, fecs.bootloader_imem_offset), (0x5d00, 0x5400, 0x900, 0x5c00));
        let img = d.read("sec2/image.bin").unwrap();
        let sec2 = LsLayout::from_desc(7, &d.read("sec2/desc.bin").unwrap(), img.len()).unwrap();
        assert_eq!((sec2.ucode_size, sec2.data_size, sec2.bootloader_imem_offset), (0x5500, 0x15700, 0xfd00));
        assert_eq!(av_list(&d.read("gr/sw_nonctx.bin").unwrap()).next(), Some((0x40880c, 0)));
        assert_eq!(aiv_list(&d.read("gr/sw_ctx.bin").unwrap()).next(), Some((0x400204, 0)));
    }
}
