//! Fixed-capacity range allocator for VRAM (and GPU VA), no heap.
//!
//! First-fit over a sorted array of free ranges; frees coalesce with their
//! neighbours. Sized for a driver that keeps at most a few hundred live
//! allocations per heap.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Range {
    pub start: u64,
    pub len: u64,
}

/// Free-range table lives in caller-provided storage: the kernel stack is
/// 16 KiB, so allocator state must never be moved around by value.
pub struct RangeAlloc {
    free: &'static mut [Range],
    n: usize,
}

/// A `static` slot handed out once as `&'static mut` (single-GPU driver; the
/// caller guarantees exclusive use).
pub struct StaticCell<T>(core::cell::UnsafeCell<T>);
unsafe impl<T> Sync for StaticCell<T> {}

impl<T> StaticCell<T> {
    pub const fn new(v: T) -> Self {
        Self(core::cell::UnsafeCell::new(v))
    }
    /// # Safety
    /// No other reference obtained from this cell may be alive.
    #[allow(clippy::mut_from_ref)]
    pub unsafe fn get_mut(&'static self) -> &'static mut T {
        unsafe { &mut *self.0.get() }
    }
}

impl RangeAlloc {
    pub fn new(free: &'static mut [Range], start: u64, len: u64) -> Self {
        free[0] = Range { start, len };
        Self { free, n: 1 }
    }

    pub fn free_bytes(&self) -> u64 {
        self.free[..self.n].iter().map(|r| r.len).sum()
    }

    /// Free runs that start and end on `align`: the largest, and the sum of all.
    pub fn runs(&self, align: u64) -> (u64, u64) {
        self.free[..self.n].iter().fold((0, 0), |(max, sum), r| {
            let len = ((r.start + r.len) & !(align - 1)).saturating_sub(r.start.next_multiple_of(align));
            (max.max(len), sum + len)
        })
    }

    pub(crate) fn allocated(&self, start: u64, end: u64) -> impl Iterator<Item = Range> + '_ {
        let mut cursor = start;
        self.free[..self.n].iter().copied().chain(core::iter::once(Range { start: end, len: 0 }))
            .filter_map(move |free| {
                assert!(free.start >= cursor && free.start + free.len <= end);
                let used = Range { start: cursor, len: free.start - cursor };
                cursor = free.start + free.len;
                (used.len != 0).then_some(used)
            })
    }

    /// `align` must be a power of two.
    pub fn alloc(&mut self, len: u64, align: u64) -> Option<u64> {
        self.alloc_at(len.next_multiple_of(align.max(1)), align)
    }

    /// As `alloc`, without rounding the length up to `align`.
    pub fn alloc_at(&mut self, len: u64, align: u64) -> Option<u64> {
        for i in 0..self.n {
            let r = self.free[i];
            let start = r.start.next_multiple_of(align);
            let pad = start - r.start;
            if pad + len > r.len {
                continue;
            }
            let tail = Range { start: start + len, len: r.len - pad - len };
            match (pad > 0, tail.len > 0) {
                (false, false) => self.remove(i),
                (false, true) => self.free[i] = tail,
                (true, false) => self.free[i].len = pad,
                (true, true) => {
                    if self.n == self.free.len() {
                        continue;
                    }
                    self.free[i].len = pad;
                    self.insert(i + 1, tail);
                }
            }
            return Some(start);
        }
        None
    }

    /// Highest-address fit (nouveau allocates instance memory top-down).
    pub fn alloc_top(&mut self, len: u64, align: u64) -> Option<u64> {
        self.alloc_top_at(len.next_multiple_of(align.max(1)), align)
    }

    /// As `alloc_top`, without rounding the length up to `align`.
    pub fn alloc_top_at(&mut self, len: u64, align: u64) -> Option<u64> {
        for i in (0..self.n).rev() {
            let r = self.free[i];
            let end = r.start + r.len;
            if end < len {
                continue;
            }
            let start = (end - len) & !(align.max(1) - 1);
            if start < r.start {
                continue;
            }
            let tail = Range { start: start + len, len: end - start - len };
            let head = Range { start: r.start, len: start - r.start };
            match (head.len > 0, tail.len > 0) {
                (false, false) => self.remove(i),
                (true, false) => self.free[i] = head,
                (false, true) => self.free[i] = tail,
                (true, true) => {
                    if self.n == self.free.len() {
                        continue;
                    }
                    self.free[i] = head;
                    self.insert(i + 1, tail);
                }
            }
            return Some(start);
        }
        None
    }

    pub fn free(&mut self, start: u64, len: u64, align: u64) {
        let len = len.next_multiple_of(align.max(1));
        let i = self.free[..self.n].partition_point(|r| r.start < start);
        let merge_prev = i > 0 && self.free[i - 1].start + self.free[i - 1].len == start;
        let merge_next = i < self.n && start + len == self.free[i].start;
        match (merge_prev, merge_next) {
            (true, true) => {
                self.free[i - 1].len += len + self.free[i].len;
                self.remove(i);
            }
            (true, false) => self.free[i - 1].len += len,
            (false, true) => {
                self.free[i].start = start;
                self.free[i].len += len;
            }
            (false, false) => {
                // with a full table the range is leaked rather than lost silently
                if self.n < self.free.len() {
                    self.insert(i, Range { start, len });
                }
            }
        }
    }

    fn remove(&mut self, i: usize) {
        self.free.copy_within(i + 1..self.n, i);
        self.n -= 1;
    }

    fn insert(&mut self, i: usize, r: Range) {
        self.free.copy_within(i..self.n, i + 1);
        self.free[i] = r;
        self.n += 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allocated_ranges_cover_only_owned_bytes() {
        let ranges = std::boxed::Box::leak(std::boxed::Box::new([Range { start: 0, len: 0 }; 8]));
        let mut a = RangeAlloc::new(ranges, 0x1000, 0x8000);
        assert!(a.allocated(0x1000, 0x9000).next().is_none());
        assert_eq!(a.alloc(0x3000, 0x1000), Some(0x1000));
        assert_eq!(a.alloc_top(0x2000, 0x1000), Some(0x7000));
        a.free(0x2000, 0x1000, 0x1000);
        assert_eq!(a.allocated(0x1000, 0x9000).collect::<std::vec::Vec<_>>(), [
            Range { start: 0x1000, len: 0x1000 }, Range { start: 0x3000, len: 0x1000 },
            Range { start: 0x7000, len: 0x2000 }]);
        assert_eq!(a.alloc(0x1000, 0x1000), Some(0x2000));
        assert_eq!(a.alloc(0x3000, 0x1000), Some(0x4000));
        assert_eq!(a.allocated(0x1000, 0x9000).collect::<std::vec::Vec<_>>(), [Range { start: 0x1000, len: 0x8000 }]);
    }

    #[test]
    fn alloc_free_coalesce() {
        let mut a = RangeAlloc::new(std::boxed::Box::leak(std::vec![Range { start: 0, len: 0 }; 8].into_boxed_slice()), 0x1000, 0x10000);
        let x = a.alloc(0x1000, 0x1000).unwrap();
        let y = a.alloc(0x2000, 0x2000).unwrap();
        let z = a.alloc(0x1000, 0x1000).unwrap();
        assert_eq!((x, y, z), (0x1000, 0x2000, 0x4000));
        a.free(y, 0x2000, 0x2000);
        assert_eq!(a.alloc(0x2000, 0x1000), Some(0x2000));
        a.free(0x2000, 0x2000, 1);
        a.free(x, 0x1000, 1);
        a.free(z, 0x1000, 1);
        assert_eq!(a.free_bytes(), 0x10000);
        assert_eq!(a.alloc(0x10000, 0x1000), Some(0x1000));
    }

    #[test]
    fn top_down() {
        let mut a = RangeAlloc::new(std::boxed::Box::leak(std::vec![Range { start: 0, len: 0 }; 4].into_boxed_slice()), 0x1000, 0x10000);
        assert_eq!(a.alloc_top(0x2000, 0x4000), Some(0xc000));
        assert_eq!(a.alloc_top(0x1000, 0x1000), Some(0x10000));
        a.free(0xc000, 0x4000, 1);
        a.free(0x10000, 0x1000, 1);
        assert_eq!(a.free_bytes(), 0x10000);
    }

    #[test]
    fn exhaustion() {
        let mut a = RangeAlloc::new(std::boxed::Box::leak(std::vec![Range { start: 0, len: 0 }; 4].into_boxed_slice()), 0, 0x4000);
        assert!(a.alloc(0x5000, 1).is_none());
        assert!(a.alloc(0x4000, 0x1000).is_some());
        assert!(a.alloc(1, 1).is_none());
    }
}
