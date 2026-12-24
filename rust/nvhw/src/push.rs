//! Kepler+ push-buffer encoding and a simple builder.
//!
//! Method header formats (NVIDIA "NV_FIFO_DMA_*", as in Mesa nv_push.h):
//!   incrementing      0x2000_0000 | count<<16 | subc<<13 | mthd>>2
//!   non-incrementing  0x6000_0000 | count<<16 | subc<<13 | mthd>>2
//!   increment-once    0xa000_0000 | count<<16 | subc<<13 | mthd>>2
//!   immediate         0x8000_0000 | data<<16  | subc<<13 | mthd>>2   (data < 0x2000)

pub const fn hdr_inc(subc: u32, mthd: u32, count: u32) -> u32 {
    0x2000_0000 | (count << 16) | (subc << 13) | (mthd >> 2)
}

pub const fn hdr_imm(subc: u32, mthd: u32, data: u32) -> u32 {
    0x8000_0000 | (data << 16) | (subc << 13) | (mthd >> 2)
}

/// Writes dwords into a caller-provided buffer.
pub struct Push<'a> {
    buf: &'a mut [u32],
    len: usize,
}

impl<'a> Push<'a> {
    pub fn new(buf: &'a mut [u32]) -> Self {
        Self { buf, len: 0 }
    }

    pub fn len(&self) -> usize {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub fn words(&self) -> &[u32] {
        &self.buf[..self.len]
    }

    fn put(&mut self, w: u32) {
        self.buf[self.len] = w;
        self.len += 1;
    }

    /// `mthd(subc, m, [d0, d1, ...])` with incrementing methods.
    pub fn mthd(&mut self, subc: u32, mthd: u32, data: &[u32]) -> &mut Self {
        self.put(hdr_inc(subc, mthd, data.len() as u32));
        for &d in data {
            self.put(d);
        }
        self
    }

    /// Immediate form when the value fits in 13 bits, else a 1-word method.
    pub fn imm(&mut self, subc: u32, mthd: u32, data: u32) -> &mut Self {
        if data < 0x2000 {
            self.put(hdr_imm(subc, mthd, data));
        } else {
            self.mthd(subc, mthd, &[data]);
        }
        self
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodings_match_nv_push() {
        // NVK: P_MTHD(p, NV9097, SET_OBJECT) on subc 0 -> 0x20010000
        assert_eq!(hdr_inc(0, 0x0000, 1), 0x2001_0000);
        // P_IMMD(p, NVC0B5, LAUNCH_DMA, 0x186) on subc 4 -> imm at 0x300
        assert_eq!(hdr_imm(4, 0x300, 0x186), 0x8186_80c0);
        let mut b = [0u32; 8];
        let mut p = Push::new(&mut b);
        p.mthd(1, 0x10, &[7, 8]).imm(1, 0x20, 0x3000);
        assert_eq!(p.words(), &[0x2002_2004, 7, 8, 0x2001_2008, 0x3000]);
    }
}
