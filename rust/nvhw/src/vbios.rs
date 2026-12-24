//! VBIOS location and image parsing.
//!
//! GP108 needs its VBIOS for devinit (the PMU runs the VBIOS DEVINIT app and
//! boot scripts) and for memory/clock tables. On the MX250 laptop the image is
//! normally supplied by the system firmware through ACPI `_ROM`; this module
//! also checks the GPU's own PROM window. Parsing follows nouveau
//! `nvkm/subdev/bios/{shadowrom,image,pcir,npde}.c` (MIT).

use crate::io::Mmio;

/// BAR0 window onto the PROM (SPI flash), 1 MiB.
pub const PROM_WINDOW: u32 = 0x300000;
pub const PROM_SIZE: u32 = 0x100000;
/// BAR0 mirror of PCI config 0x50; bit 0 = "PCI ROM shadow" (PROM hidden while set).
pub const PCI_ROM_SHADOW: u32 = 0x088050;

const IFR_SIGNATURE: u32 = 0x4947_564e; // "NVGI"
const ROM_DIRECTORY_ID: u32 = 0x4452_4652; // "RFRD"
const SIG_PCIR: u32 = 0x5249_4350;
const SIG_RGIS: u32 = 0x5349_4752;
const SIG_NPDS: u32 = 0x5344_504e;
const SIG_NPDE: u32 = 0x4544_504e;

/// Random-access view of a ROM image (MMIO window or a byte slice).
pub trait Rom {
    fn rd32(&self, off: u32) -> u32;
    fn size(&self) -> u32;

    fn rd8(&self, off: u32) -> u8 {
        (self.rd32(off & !3) >> ((off & 3) * 8)) as u8
    }

    fn rd16(&self, off: u32) -> u16 {
        u16::from(self.rd8(off)) | (u16::from(self.rd8(off + 1)) << 8)
    }
}

impl Rom for [u8] {
    fn rd32(&self, off: u32) -> u32 {
        let o = off as usize;
        match self.get(o..o + 4) {
            Some(b) => u32::from_le_bytes([b[0], b[1], b[2], b[3]]),
            None => 0xffff_ffff,
        }
    }
    fn size(&self) -> u32 {
        self.len().min(u32::MAX as usize) as u32
    }
}

/// The PROM as seen through BAR0. Only valid while the ROM shadow bit is clear
/// (see [`PromAccess`]).
pub struct PromWindow<'a, M: Mmio + ?Sized>(pub &'a M);

impl<M: Mmio + ?Sized> Rom for PromWindow<'_, M> {
    fn rd32(&self, off: u32) -> u32 {
        if off >= PROM_SIZE { 0xffff_ffff } else { self.0.rd32(PROM_WINDOW + off) }
    }
    fn size(&self) -> u32 {
        PROM_SIZE
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RomError {
    BadIfrVersion(u8),
    NoRomDirectory,
    OffsetTooLarge(u32),
    NoPciRomSignature(u32),
    NoPcir(u32),
}

/// Offset of the PCI ROM header inside the ROM, skipping an IFR header if one
/// is present (nvbios_prom_init).
pub fn pci_rom_offset<R: Rom + ?Sized>(r: &R) -> Result<u32, RomError> {
    if r.rd32(0) != IFR_SIGNATURE {
        return Ok(0);
    }
    let fixed1 = r.rd32(4);
    let off = match (fixed1 >> 8) & 0xff {
        1 | 2 => {
            let data_size = (fixed1 >> 16) & 0x7fff;
            r.rd32(data_size + 4)
        }
        3 => {
            let data_size = r.rd32(8) & 0x000f_ffff;
            let dir = r.rd32(data_size).wrapping_add(4096);
            if r.rd32(dir) != ROM_DIRECTORY_ID {
                return Err(RomError::NoRomDirectory);
            }
            r.rd32(dir + 8)
        }
        v => return Err(RomError::BadIfrVersion(v as u8)),
    };
    if off >= PROM_SIZE {
        return Err(RomError::OffsetTooLarge(off));
    }
    if r.rd16(off) != 0xaa55 {
        return Err(RomError::NoPciRomSignature(off));
    }
    Ok(off)
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Image {
    pub base: u32,
    pub size: u32,
    /// PCIR code type: 0x00 x86 legacy, 0x03 EFI, 0x70 NVIDIA "NBSI"/firmware
    pub code_type: u8,
    pub last: bool,
    pub vendor: u16,
    pub device: u16,
}

/// Parses the image header at `base` (nvbios_imagen).
pub fn image_at<R: Rom + ?Sized>(r: &R, base: u32) -> Result<Image, RomError> {
    match r.rd16(base) {
        0xaa55 | 0xbb77 | 0x4e56 => {}
        _ => return Err(RomError::NoPciRomSignature(base)),
    }
    let p = u32::from(r.rd16(base + 0x18));
    if p == 0 {
        return Err(RomError::NoPcir(base));
    }
    let pcir = base + p;
    if !matches!(r.rd32(pcir), SIG_PCIR | SIG_RGIS | SIG_NPDS) {
        return Err(RomError::NoPcir(base));
    }
    let hdr = u32::from(r.rd16(pcir + 0x0a));
    let mut img = Image {
        base,
        size: u32::from(r.rd16(pcir + 0x10)) * 512,
        code_type: r.rd8(pcir + 0x14),
        last: r.rd8(pcir + 0x15) & 0x80 != 0,
        vendor: r.rd16(pcir + 0x04),
        device: r.rd16(pcir + 0x06),
    };
    if img.code_type == 0x70 {
        img.last = true;
    } else {
        let npde = (pcir + hdr + 0x0f) & !0x0f;
        if r.rd32(npde) == SIG_NPDE {
            img.size = u32::from(r.rd16(npde + 0x08)) * 512;
            img.last = r.rd8(npde + 0x0a) & 0x80 != 0;
        }
    }
    Ok(img)
}

/// Walks the image chain from `start`, calling `f` for each image; returns
/// the total length covered. Stops at the last image, a bad header, or after
/// 8 images.
pub fn walk_images<R: Rom + ?Sized>(r: &R, start: u32, mut f: impl FnMut(&Image)) -> u32 {
    let mut base = start;
    for _ in 0..8 {
        let Ok(img) = image_at(r, base) else { break };
        if img.size == 0 || base.saturating_add(img.size) > r.size() {
            break;
        }
        f(&img);
        base += img.size;
        if img.last {
            break;
        }
    }
    base - start
}

/// Finds the BIT table signature `FF B8 'B' 'I' 'T'` (nvbios_findstr) in
/// `[start, start+len)`.
pub fn find_bit<R: Rom + ?Sized>(r: &R, start: u32, len: u32) -> Option<u32> {
    const SIG: [u8; 5] = [0xff, 0xb8, b'B', b'I', b'T'];
    let end = start.saturating_add(len).min(r.size()).saturating_sub(SIG.len() as u32);
    (start..end).find(|&o| SIG.iter().enumerate().all(|(i, &b)| r.rd8(o + i as u32) == b))
}

/// FNV-1a 64 over `[base, base+size)`, to compare images from different sources.
pub fn fnv1a64<R: Rom + ?Sized>(r: &R, base: u32, size: u32) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    let mut o = base;
    while o < base + size {
        let w = r.rd32(o).to_le_bytes();
        for &b in w.iter().take((base + size - o).min(4) as usize) {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        o += 4;
    }
    h
}

/// Clears the ROM-shadow bit so the PROM window decodes, and puts the
/// original value back when dropped (nvbios_prom_init / _fini).
pub struct PromAccess<'a, W: MmioWrite + ?Sized> {
    bar0: &'a W,
    saved: u32,
}

/// The first write-capable access in the project; kept separate from [`Mmio`]
/// so read-only code cannot write by accident.
pub trait MmioWrite: Mmio {
    fn wr32(&self, off: u32, value: u32);
}

impl<'a, W: MmioWrite + ?Sized> PromAccess<'a, W> {
    pub fn enable(bar0: &'a W) -> Self {
        let saved = bar0.rd32(PCI_ROM_SHADOW);
        bar0.wr32(PCI_ROM_SHADOW, saved & !1);
        Self { bar0, saved }
    }

    pub fn saved(&self) -> u32 {
        self.saved
    }
}

impl<W: MmioWrite + ?Sized> Drop for PromAccess<'_, W> {
    fn drop(&mut self) {
        self.bar0.wr32(PCI_ROM_SHADOW, self.saved);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::vec;
    use std::vec::Vec;

    /// Two-image ROM: x86 legacy image (with NPDE) + EFI image.
    fn sample_rom() -> Vec<u8> {
        let mut r = vec![0u8; 0x10000];
        let put16 = |r: &mut Vec<u8>, o: usize, v: u16| r[o..o + 2].copy_from_slice(&v.to_le_bytes());
        // image 0 at 0: 0x55AA, PCIR at 0x40
        put16(&mut r, 0, 0xaa55);
        put16(&mut r, 0x18, 0x40);
        r[0x40..0x44].copy_from_slice(b"PCIR");
        put16(&mut r, 0x44, 0x10de);
        put16(&mut r, 0x46, 0x1d13);
        put16(&mut r, 0x4a, 0x18); // PCIR length
        put16(&mut r, 0x50, 0x10); // 8 KiB per PCIR (NPDE overrides)
        r[0x54] = 0x00;
        r[0x55] = 0x00;
        // NPDE at (0x40+0x18+0xf)&~0xf = 0x60
        r[0x60..0x64].copy_from_slice(b"NPDE");
        put16(&mut r, 0x68, 0x40); // 32 KiB
        r[0x6a] = 0x00;
        // BIT signature inside image 0
        r[0x1000..0x1005].copy_from_slice(&[0xff, 0xb8, b'B', b'I', b'T']);
        // image 1 at 0x8000: EFI, last
        put16(&mut r, 0x8000, 0xaa55);
        put16(&mut r, 0x8018, 0x1c);
        r[0x801c..0x8020].copy_from_slice(b"PCIR");
        put16(&mut r, 0x8026, 0x18);
        put16(&mut r, 0x802c, 0x20); // 16 KiB
        r[0x8030] = 0x03;
        r[0x8031] = 0x80;
        // NPDE for image 1 says the same and last
        r[0x8040..0x8044].copy_from_slice(b"NPDE");
        put16(&mut r, 0x8048, 0x20);
        r[0x804a] = 0x80;
        r
    }

    #[test]
    fn parses_image_chain() {
        let rom = sample_rom();
        let r: &[u8] = &rom;
        assert_eq!(pci_rom_offset(r), Ok(0));
        let mut imgs = Vec::new();
        let total = walk_images(r, 0, |i| imgs.push(*i));
        assert_eq!(imgs.len(), 2);
        assert_eq!((imgs[0].vendor, imgs[0].device, imgs[0].size, imgs[0].code_type), (0x10de, 0x1d13, 0x8000, 0));
        assert_eq!((imgs[1].base, imgs[1].size, imgs[1].code_type, imgs[1].last), (0x8000, 0x4000, 3, true));
        assert_eq!(total, 0xc000);
        assert_eq!(find_bit(r, 0, 0x8000), Some(0x1000));
    }

    #[test]
    fn empty_prom_reports_no_signature() {
        let rom = vec![0xffu8; 0x1000];
        let r: &[u8] = &rom;
        assert_eq!(pci_rom_offset(r), Ok(0));
        assert_eq!(image_at(r, 0), Err(RomError::NoPciRomSignature(0)));
        assert_eq!(walk_images(r, 0, |_| {}), 0);
    }

    #[test]
    fn ifr_v1_header_is_skipped() {
        let mut rom = vec![0u8; 0x20000];
        rom[0..4].copy_from_slice(&IFR_SIGNATURE.to_le_bytes());
        rom[4..8].copy_from_slice(&((0x100u32 << 16) | (1 << 8)).to_le_bytes());
        rom[0x104..0x108].copy_from_slice(&0x1000u32.to_le_bytes());
        rom[0x1000..0x1002].copy_from_slice(&0xaa55u16.to_le_bytes());
        let r: &[u8] = &rom;
        assert_eq!(pci_rom_offset(r), Ok(0x1000));
    }

    struct Regs(core::cell::RefCell<std::collections::BTreeMap<u32, u32>>);
    impl Mmio for Regs {
        fn rd32(&self, off: u32) -> u32 {
            *self.0.borrow().get(&off).unwrap_or(&0)
        }
        fn len(&self) -> u64 {
            16 << 20
        }
    }
    impl MmioWrite for Regs {
        fn wr32(&self, off: u32, v: u32) {
            self.0.borrow_mut().insert(off, v);
        }
    }

    #[test]
    fn prom_access_restores_shadow_bit() {
        let regs = Regs(Default::default());
        regs.wr32(PCI_ROM_SHADOW, 0x0000_0001);
        {
            let a = PromAccess::enable(&regs);
            assert_eq!(a.saved(), 1);
            assert_eq!(regs.rd32(PCI_ROM_SHADOW), 0);
        }
        assert_eq!(regs.rd32(PCI_ROM_SHADOW), 1);
    }
}

/// A shadowed VBIOS: the image chain read from ROM/ACPI, with nouveau's
/// address translation (`nvbios_addr`): offsets at or beyond the first image's
/// size refer into the first NVIDIA ucode image (type 0xe0).
pub struct Vbios<'a> {
    data: &'a [u8],
    image0_size: u32,
    imaged_addr: u32,
    bit_offset: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VbiosError {
    Rom(RomError),
    NoBit,
    NoBitEntry(u8),
    BadBitEntry(u8),
    NoPmuTable,
    NoPmuApp(u8),
    BadThermalGpio,
    OutOfBounds(u32),
}

impl From<RomError> for VbiosError {
    fn from(e: RomError) -> Self {
        VbiosError::Rom(e)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BitEntry {
    pub id: u8,
    pub version: u8,
    pub length: u16,
    pub offset: u16,
}

/// A falcon application in the 'p' (PMU) table (nvbios_pmuRm). `*_pmu` are
/// addresses in the PMU's IMEM/DMEM; the others are VBIOS offsets.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PmuApp {
    pub kind: u8,
    pub init_addr_pmu: u32,
    pub args_addr_pmu: u32,
    pub boot_addr: u32,
    pub boot_addr_pmu: u32,
    pub boot_size: u32,
    pub code_addr: u32,
    pub code_addr_pmu: u32,
    pub code_size: u32,
    pub data_addr: u32,
    pub data_addr_pmu: u32,
    pub data_size: u32,
}

/// PMU application types used by devinit (gm200_devinit_post / _preos).
pub const PMU_APP_PRE_OS: u8 = 0x01;
pub const PMU_APP_DEVINIT: u8 = 0x04;

/// Boot-script inputs from BIT 'I' (v1, length >= 0x1c), VBIOS offsets.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct InitTables {
    /// tables referenced by script opcodes
    pub tables: u32,
    pub tables_len: u32,
    /// the boot scripts
    pub scripts: u32,
    pub scripts_len: u32,
}

impl<'a> Vbios<'a> {
    /// `data` starts at the PCI ROM header of the first image.
    pub fn new(data: &'a [u8]) -> Result<Self, VbiosError> {
        let first = image_at(data, 0)?;
        let mut imaged_addr = 0;
        let mut base = first.base;
        let mut img = first;
        for _ in 0..8 {
            if img.last {
                break;
            }
            base += img.size;
            match image_at(data, base) {
                Ok(i) => {
                    if i.code_type == 0xe0 {
                        imaged_addr = i.base;
                        break;
                    }
                    img = i;
                }
                Err(_) => break,
            }
        }
        let bit = find_bit(data, 0, first.size).ok_or(VbiosError::NoBit)?;
        Ok(Self { data, image0_size: first.size, imaged_addr, bit_offset: bit })
    }

    pub fn bit_offset(&self) -> u32 {
        self.bit_offset
    }

    pub fn image0_size(&self) -> u32 {
        self.image0_size
    }

    pub fn imaged_addr(&self) -> u32 {
        self.imaged_addr
    }

    /// nvbios_addr
    pub fn translate(&self, addr: u32) -> u32 {
        if addr >= self.image0_size && self.imaged_addr != 0 {
            addr - self.image0_size + self.imaged_addr
        } else {
            addr
        }
    }

    fn checked(&self, addr: u32, size: u32) -> Result<usize, VbiosError> {
        let a = self.translate(addr);
        if (a as usize).checked_add(size as usize).is_none_or(|e| e > self.data.len()) {
            return Err(VbiosError::OutOfBounds(addr));
        }
        Ok(a as usize)
    }

    pub fn rd8(&self, addr: u32) -> Result<u8, VbiosError> {
        Ok(self.data[self.checked(addr, 1)?])
    }

    pub fn rd16(&self, addr: u32) -> Result<u16, VbiosError> {
        let a = self.checked(addr, 2)?;
        Ok(u16::from_le_bytes([self.data[a], self.data[a + 1]]))
    }

    pub fn rd32(&self, addr: u32) -> Result<u32, VbiosError> {
        let a = self.checked(addr, 4)?;
        Ok(u32::from_le_bytes([self.data[a], self.data[a + 1], self.data[a + 2], self.data[a + 3]]))
    }

    /// Bytes `[addr, addr+len)` after translation (the range must not straddle
    /// the translation boundary, which holds for every table nouveau uploads).
    pub fn slice(&self, addr: u32, len: u32) -> Result<&'a [u8], VbiosError> {
        let a = self.checked(addr, len)?;
        Ok(&self.data[a..a + len as usize])
    }

    /// Iterates BIT entries (bit_entry): header byte 9 = entry size, 10 = count,
    /// entries start at +12.
    pub fn bit_entries(&self) -> impl Iterator<Item = BitEntry> + '_ {
        let size = self.rd8(self.bit_offset + 9).unwrap_or(0) as u32;
        let count = self.rd8(self.bit_offset + 10).unwrap_or(0) as u32;
        (0..count).filter_map(move |i| {
            let e = self.bit_offset + 12 + i * size;
            Some(BitEntry {
                id: self.rd8(e).ok()?,
                version: self.rd8(e + 1).ok()?,
                length: self.rd16(e + 2).ok()?,
                offset: self.rd16(e + 4).ok()?,
            })
        })
    }

    pub fn bit_entry(&self, id: u8) -> Result<BitEntry, VbiosError> {
        self.bit_entries().find(|e| e.id == id).ok_or(VbiosError::NoBitEntry(id))
    }

    /// Every entry of the PMU table as (type, data pointer) (nvbios_pmuEp).
    pub fn pmu_table(&self) -> Result<impl Iterator<Item = (u8, u32)> + '_, VbiosError> {
        let p = self.bit_entry(b'p')?;
        if p.version != 2 || p.length < 4 {
            return Err(VbiosError::BadBitEntry(b'p'));
        }
        let t = self.rd32(u32::from(p.offset))?;
        if t == 0 {
            return Err(VbiosError::NoPmuTable);
        }
        let hdr = u32::from(self.rd8(t + 1)?);
        let len = u32::from(self.rd8(t + 2)?);
        let cnt = u32::from(self.rd8(t + 3)?);
        Ok((0..cnt).filter_map(move |i| {
            let e = t + hdr + i * len;
            Some((self.rd8(e).ok()?, self.rd32(e + 2).ok()?))
        }))
    }

    /// nvbios_pmuRm
    pub fn pmu_app(&self, kind: u8) -> Result<PmuApp, VbiosError> {
        let data = self
            .pmu_table()?
            .find(|&(t, d)| t == kind && d != 0)
            .map(|(_, d)| d)
            .ok_or(VbiosError::NoPmuApp(kind))?;
        let r = |o| self.rd32(data + o);
        let boot_addr = data + 0x30;
        let boot_addr_pmu = r(0x10)?.wrapping_add(r(0x18)?);
        let boot_size = r(0x1c)?.wrapping_sub(r(0x18)?);
        Ok(PmuApp {
            kind,
            init_addr_pmu: r(0x08)?,
            args_addr_pmu: r(0x0c)?,
            boot_addr,
            boot_addr_pmu,
            boot_size,
            code_addr: boot_addr + boot_size,
            code_addr_pmu: boot_addr_pmu + boot_size,
            code_size: r(0x20)?,
            data_addr: data + 0x30 + r(0x24)?,
            data_addr_pmu: r(0x28)?,
            data_size: r(0x2c)?,
        })
    }

    /// BIT 'I' fields used by gm200_devinit_post.
    pub fn init_tables(&self) -> Result<InitTables, VbiosError> {
        let i = self.bit_entry(b'I')?;
        if i.version != 1 || i.length < 0x1c {
            return Err(VbiosError::BadBitEntry(b'I'));
        }
        let o = u32::from(i.offset);
        Ok(InitTables {
            tables: self.rd16(o + 0x14)?.into(),
            tables_len: self.rd16(o + 0x16)?.into(),
            scripts: self.rd16(o + 0x18)?.into(),
            scripts_len: self.rd16(o + 0x1a)?.into(),
        })
    }

    /// DCB 4.1 GPIO input selector 0x15 (THERMAL_ALERT); retain the board's polarity.
    pub fn thermal_alert_gpio(&self) -> Result<(u8, bool), VbiosError> {
        let dcb = u32::from(self.rd16(0x36)?);
        if dcb == 0 || self.rd8(dcb)? < 0x40 || self.rd8(dcb + 1)? < 0x0c {
            return Err(VbiosError::BadThermalGpio);
        }
        let gpio = u32::from(self.rd16(dcb + 0x0a)?);
        let h = self.slice(gpio, 4)?;
        if gpio == 0 || h[0] != 0x41 || h[1] < 6 || h[2] > 64 || h[3] < 5 {
            return Err(VbiosError::BadThermalGpio);
        }
        let entries = self.slice(gpio + u32::from(h[1]), u32::from(h[2]) * u32::from(h[3]))?;
        let mut found = None;
        for e in entries.chunks_exact(usize::from(h[3])) {
            if e[3] & 0x1f != 0x16 || e[1] == 0xff { continue; }
            let logs = (e[4] >> 4 & 3, e[4] >> 6 & 3);
            if e[0] & 0x3f >= 32 || !matches!(logs, (2, 3) | (3, 2)) || found.is_some() {
                return Err(VbiosError::BadThermalGpio);
            }
            found = Some((e[0] & 0x3f, logs == (3, 2)));
        }
        found.ok_or(VbiosError::BadThermalGpio)
    }
}

#[cfg(test)]
mod real_image {
    //! Runs against the dumped MX250 VBIOS when `NVHW_VBIOS` points at it
    //! (the image is NVIDIA/Lenovo firmware and is not in the repository).
    use super::*;

    fn image() -> Option<std::vec::Vec<u8>> {
        std::fs::read(std::env::var("NVHW_VBIOS").ok()?).ok()
    }

    #[test]
    fn mx250_devinit_inputs() {
        let Some(img) = image() else { return };
        // Bare-metal _ROM returns the whole padded region; the kext trims it to the chain.
        assert_eq!(walk_images(img.as_slice(), 0, |_| {}), 182272);
        let acpi = &img[..182272];
        assert_eq!(fnv1a64(acpi, 0, acpi.len() as u32), 0xef32_5483_a934_b3a3);
        assert_eq!(Vbios::new(acpi).expect("ACPI ROM").thermal_alert_gpio().unwrap(), (9, true));
        let v = Vbios::new(&img).expect("parse");
        assert!(v.imaged_addr() > 0, "no ucode image");
        let dev = v.pmu_app(PMU_APP_DEVINIT).expect("DEVINIT app");
        assert!(dev.boot_size > 0 && dev.code_size > 0 && dev.data_size > 0);
        assert!(v.slice(dev.code_addr, dev.code_size).is_ok());
        assert!(v.slice(dev.data_addr, dev.data_size).is_ok());
        let it = v.init_tables().expect("BIT I");
        assert!(it.scripts_len > 0);
        assert!(v.slice(it.tables, it.tables_len).is_ok());
        assert!(v.slice(it.scripts, it.scripts_len).is_ok());
    }
}
