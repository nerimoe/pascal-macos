//! PCI configuration-space parsing.

use crate::io::PciConfig;

pub const VENDOR_NVIDIA: u16 = 0x10de;
pub const DEVICE_MX250: u16 = 0x1d13;

pub const CAP_ID_PM: u8 = 0x01;
pub const CAP_ID_MSI: u8 = 0x05;
pub const CAP_ID_PCIE: u8 = 0x10;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CapKind {
    Standard,
    Extended,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cap {
    pub kind: CapKind,
    pub id: u16,
    pub offset: u16,
}

/// Walks the standard then the extended capability list. Both walks are
/// bounded and reject offsets that go backwards into the header, so a corrupt
/// or hostile list cannot loop.
pub fn capabilities<P: PciConfig + ?Sized>(cfg: &P, mut f: impl FnMut(Cap)) {
    let mut ptr = u16::from(cfg.read8(0x34) & 0xfc);
    let mut guard = 0;
    while ptr >= 0x40 && guard < 48 {
        let hdr = cfg.read16(ptr);
        f(Cap { kind: CapKind::Standard, id: hdr & 0xff, offset: ptr });
        ptr = (hdr >> 8) & 0xfc;
        guard += 1;
    }

    let mut off: u16 = 0x100;
    guard = 0;
    while (0x100..0x1000).contains(&off) && guard < 64 {
        let hdr = cfg.read32(off);
        if hdr == 0 || hdr == 0xffff_ffff {
            break;
        }
        f(Cap { kind: CapKind::Extended, id: (hdr & 0xffff) as u16, offset: off });
        off = ((hdr >> 20) & 0xffc) as u16;
        guard += 1;
    }
}

pub fn find_cap<P: PciConfig + ?Sized>(cfg: &P, id: u8) -> Option<u16> {
    let mut found = None;
    capabilities(cfg, |c| {
        if found.is_none() && c.kind == CapKind::Standard && c.id == u16::from(id) {
            found = Some(c.offset);
        }
    });
    found
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LinkStatus {
    pub speed: u8,
    pub width: u8,
}

pub fn link_status<P: PciConfig + ?Sized>(cfg: &P) -> Option<LinkStatus> {
    let off = find_cap(cfg, CAP_ID_PCIE)?;
    let v = cfg.read16(off + 0x12);
    Some(LinkStatus { speed: (v & 0xf) as u8, width: ((v >> 4) & 0x3f) as u8 })
}

/// Current D-state from the PM capability's PMCSR.
pub fn power_state<P: PciConfig + ?Sized>(cfg: &P) -> Option<u8> {
    let off = find_cap(cfg, CAP_ID_PM)?;
    Some((cfg.read16(off + 4) & 3) as u8)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::vec::Vec;

    /// MX250 config space as captured on the host with lspci (caps at 0x60,
    /// 0x68, 0x78; extended 0x100, 0x250, 0x258, 0x128, 0x420).
    pub struct FakeCfg(pub [u32; 1024]);

    impl FakeCfg {
        pub fn mx250() -> Self {
            let mut c = [0u32; 1024];
            let mut w = |off: usize, v: u32| c[off / 4] = v;
            w(0x00, 0x1d13_10de);
            w(0x04, 0x0010_0007);
            w(0x08, 0x0302_00a1);
            w(0x34, 0x60);
            w(0x60, 0x0003_6801); // PM -> 0x68
            w(0x64, 0x0000_0000); // D0
            w(0x68, 0x0080_7805); // MSI -> 0x78
            w(0x78, 0x0002_0010); // PCIe, end
            w(0x88, 0x1043_0000); // LNKSTA at +0x12: 8GT/s(3) x4
            w(0x100, 0x2501_0002);
            w(0x250, 0x2581_0018);
            w(0x258, 0x1281_001e);
            w(0x128, 0x4201_0004);
            w(0x420, 0x0002_0001);
            Self(c)
        }
    }

    impl PciConfig for FakeCfg {
        fn read32(&self, off: u16) -> u32 {
            self.0[usize::from(off) / 4]
        }
    }

    #[test]
    fn walks_mx250_caps() {
        let cfg = FakeCfg::mx250();
        let mut caps = Vec::new();
        capabilities(&cfg, |c| caps.push((c.kind, c.id, c.offset)));
        assert_eq!(
            caps,
            [
                (CapKind::Standard, 0x01, 0x60),
                (CapKind::Standard, 0x05, 0x68),
                (CapKind::Standard, 0x10, 0x78),
                (CapKind::Extended, 0x0002, 0x100),
                (CapKind::Extended, 0x0018, 0x250),
                (CapKind::Extended, 0x001e, 0x258),
                (CapKind::Extended, 0x0004, 0x128),
                (CapKind::Extended, 0x0001, 0x420),
            ]
        );
        assert_eq!(link_status(&cfg), Some(LinkStatus { speed: 3, width: 4 }));
        assert_eq!(power_state(&cfg), Some(0));
    }

    #[test]
    fn self_loop_is_bounded() {
        let mut cfg = FakeCfg::mx250();
        cfg.0[0x60 / 4] = 0x0000_6001; // PM points at itself
        cfg.0[0x100 / 4] = 0x1001_0002; // ext cap points at itself
        let mut n = 0;
        capabilities(&cfg, |_| n += 1);
        assert_eq!(n, 48 + 64);
    }
}
