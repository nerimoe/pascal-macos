//! TOP device-info table (0x022700, 64 entries), gk104 format.
//! nouveau `subdev/top/gk104.c` (gk104_top_parse).

use crate::io::Mmio;

pub const TOP_INFO: u32 = 0x022700;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Gr,
    Ce(u8),
    Sec2,
    Nvdec(u8),
    Nvenc(u8),
    Other(u32),
}

/// One engine. Fields are `None` when the table did not provide them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TopEntry {
    pub kind: Kind,
    pub inst: u8,
    pub addr: u32,
    pub fault: Option<u8>,
    pub engine: Option<u8>,
    pub runlist: Option<u8>,
    pub intr: Option<u8>,
    pub reset: Option<u8>,
}

pub struct Top {
    pub entries: [Option<TopEntry>; 16],
    pub count: usize,
}

impl Top {
    pub fn parse<M: Mmio + ?Sized>(bar0: &M) -> Self {
        let mut t = Top { entries: [None; 16], count: 0 };
        let blank = TopEntry { kind: Kind::Other(!0), inst: 0, addr: 0, fault: None, engine: None, runlist: None, intr: None, reset: None };
        let mut cur = blank;
        let mut ty = !0u32;
        for i in 0..64 {
            let d = bar0.rd32(TOP_INFO + i * 4);
            match d & 3 {
                0 => continue,
                1 => {
                    cur.inst = ((d & 0x3c00_0000) >> 26) as u8;
                    cur.addr = d & 0x00ff_f000;
                    if d & 4 != 0 {
                        cur.fault = Some(((d & 0x3f8) >> 3) as u8);
                    }
                }
                2 => {
                    if d & 0x20 != 0 {
                        cur.engine = Some(((d & 0x3c00_0000) >> 26) as u8);
                    }
                    if d & 0x10 != 0 {
                        cur.runlist = Some(((d & 0x01e0_0000) >> 21) as u8);
                    }
                    if d & 0x8 != 0 {
                        cur.intr = Some(((d & 0x000f_8000) >> 15) as u8);
                    }
                    if d & 0x4 != 0 {
                        cur.reset = Some(((d & 0x3e00) >> 9) as u8);
                    }
                }
                _ => ty = (d & 0x7fff_fffc) >> 2,
            }
            if d & 0x8000_0000 != 0 {
                continue;
            }
            cur.kind = match ty {
                0 => Kind::Gr,
                1 => Kind::Ce(0),
                2 => Kind::Ce(1),
                3 => Kind::Ce(2),
                0xd => Kind::Sec2,
                0xe => Kind::Nvenc(cur.inst),
                0xf => Kind::Nvenc(1),
                0x10 => Kind::Nvdec(cur.inst),
                0x13 => Kind::Ce(cur.inst),
                x => Kind::Other(x),
            };
            if t.count < t.entries.len() {
                t.entries[t.count] = Some(cur);
                t.count += 1;
            }
            cur = blank;
            ty = !0;
        }
        t
    }

    pub fn iter(&self) -> impl Iterator<Item = &TopEntry> {
        self.entries[..self.count].iter().flatten()
    }

    pub fn find(&self, kind: Kind) -> Option<&TopEntry> {
        self.iter().find(|e| e.kind == kind)
    }
}
