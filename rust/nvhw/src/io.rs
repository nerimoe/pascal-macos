//! Platform-neutral access traits. The kext implements them over IOKit; tests
//! implement them over in-memory register files.

use core::fmt;

/// PCI configuration space of one function (4 KiB with ECAM).
pub trait PciConfig {
    fn read32(&self, off: u16) -> u32;

    fn read16(&self, off: u16) -> u16 {
        (self.read32(off & !3) >> ((off & 2) * 8)) as u16
    }

    fn read8(&self, off: u16) -> u8 {
        (self.read32(off & !3) >> ((off & 3) * 8)) as u8
    }
}

/// A mapped MMIO BAR. Only reads exist at this stage of the project.
pub trait Mmio {
    fn rd32(&self, off: u32) -> u32;
    fn len(&self) -> u64;
}

/// Services the environment provides.
pub trait Env {
    fn sleep_ms(&self, ms: u32);
    /// Busy-wait; for register pulses that must be short.
    fn delay_us(&self, us: u32) {
        self.sleep_ms(us.div_ceil(1000));
    }
    fn log(&self, args: fmt::Arguments<'_>);
}

/// Where results are published (the kext turns paths like `Config/VendorID`
/// into nested I/O Registry dictionaries).
pub trait Sink {
    fn num(&mut self, path: &str, value: u64, bits: u8);
    fn text(&mut self, path: &str, value: &str);
    fn flag(&mut self, path: &str, value: bool);
    /// Binary data; `append` adds to an existing value at `path`.
    fn bytes(&mut self, _path: &str, _chunk: &[u8], _append: bool) {}
}

/// Fixed-size formatting buffer for `no_std` callers that need a `&str`.
pub struct StackStr<const N: usize> {
    buf: [u8; N],
    len: usize,
}

impl<const N: usize> StackStr<N> {
    pub const fn new() -> Self {
        Self { buf: [0; N], len: 0 }
    }

    pub fn as_str(&self) -> &str {
        // only whole UTF-8 sequences are ever appended
        core::str::from_utf8(&self.buf[..self.len]).unwrap_or("")
    }

    pub fn clear(&mut self) {
        self.len = 0;
    }
}

impl<const N: usize> Default for StackStr<N> {
    fn default() -> Self {
        Self::new()
    }
}

impl<const N: usize> fmt::Write for StackStr<N> {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        let room = N - self.len;
        let mut take = s.len().min(room);
        while take > 0 && !s.is_char_boundary(take) {
            take -= 1;
        }
        self.buf[self.len..self.len + take].copy_from_slice(&s.as_bytes()[..take]);
        self.len += take;
        if take < s.len() { Err(fmt::Error) } else { Ok(()) }
    }
}
