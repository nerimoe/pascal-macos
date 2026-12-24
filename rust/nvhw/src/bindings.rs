//! Ownership of user GPU VA ranges; updates are prepared separately from live PTEs.
use crate::{device::USER_VA_START, gr::KERNEL_VA_BASE};

pub const MAX_BINDINGS: usize = 32768;

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Binding {
    pub va: u64,
    pub size: u64,
    pub handle: u32,
    pub pad: u32,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Error { Invalid, Full }

/// Replace a range in sorted, disjoint `old`; handle zero removes ownership.
/// `next` is scratch: the caller commits it only after PTE writes and TLB flush succeed.
pub fn replace(old: &[Binding], next: &mut [Binding], va: u64, size: u64, handle: u32) -> Result<usize, Error> {
    let end = va.checked_add(size).ok_or(Error::Invalid)?;
    if size == 0 || (va | size) & 4095 != 0 || va < USER_VA_START || end > KERNEL_VA_BASE {
        return Err(Error::Invalid);
    }
    let mut count = 0;
    let mut push = |b: Binding| -> Result<(), Error> {
        if count > 0 && next[count - 1].handle == b.handle && next[count - 1].va + next[count - 1].size == b.va {
            next[count - 1].size += b.size;
        } else {
            let slot = next.get_mut(count).ok_or(Error::Full)?;
            *slot = b;
            count += 1;
        }
        Ok(())
    };
    let mut inserted = handle == 0;
    for &b in old {
        let b_end = b.va + b.size;
        if b_end <= va {
            push(b)?;
            continue;
        }
        if b.va < va {
            push(Binding { size: va - b.va, ..b })?;
        }
        if !inserted {
            push(Binding { va, size, handle, pad: 0 })?;
            inserted = true;
        }
        if b_end > end {
            let start = b.va.max(end);
            push(Binding { va: start, size: b_end - start, ..b })?;
        }
    }
    if !inserted { push(Binding { va, size, handle, pad: 0 })?; }
    Ok(count)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn split_replace_coalesce_and_capacity() {
        let b = Binding { va: USER_VA_START, size: 4 * 4096, handle: 1, pad: 0 };
        let mut next = [Binding::default(); 3];
        assert_eq!(replace(&[b], &mut next, b.va + 4096, 4096, 2), Ok(3));
        assert_eq!(next.map(|b| (b.va, b.size, b.handle)), [(b.va,4096,1),(b.va+4096,4096,2),(b.va+8192,8192,1)]);
        let split = next;
        assert_eq!(replace(&split, &mut next, b.va + 4096, 4096, 1), Ok(1));
        assert_eq!(next[0], b);
        assert_eq!(replace(&[b], &mut next[..1], b.va + 4096, 4096, 0), Err(Error::Full));
        assert_eq!(replace(&[b], &mut next, b.va, b.size, 0), Ok(0));
        assert_eq!(replace(&[], &mut next[..0], b.va, b.size, 1), Err(Error::Full));
        assert_eq!(core::mem::size_of::<Binding>(), 24);
    }

    #[test]
    fn rejects_invalid_ranges() {
        for (va, size) in [(0,4096),(USER_VA_START,0),(USER_VA_START+1,4096),
            (USER_VA_START,4095),(KERNEL_VA_BASE,4096),(u64::MAX-4095,8192)] {
            assert_eq!(replace(&[], &mut [Binding::default(); 2], va, size, 1), Err(Error::Invalid));
        }
        assert_eq!(replace(&[], &mut [Binding::default(); 2], KERNEL_VA_BASE-4096, 4096, 1), Ok(1));
    }

    #[test]
    fn interval_updates_match_page_ownership() {
        let mut old = std::vec::Vec::new();
        let mut pages = [0u32; 64];
        let mut seed = 42u64;
        for _ in 0..10000 {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
            let start = (seed >> 32) as usize % pages.len();
            let len = 1 + (seed >> 16) as usize % (pages.len() - start);
            let handle = (seed % 5) as u32;
            let before = old.clone();
            let mut next = std::vec![Binding::default(); old.len() + 2];
            let n = replace(&old, &mut next, USER_VA_START + start as u64 * 4096, len as u64 * 4096, handle).unwrap();
            assert_eq!(old, before);
            pages[start..start+len].fill(handle);
            next.truncate(n);
            let mut actual = [0; 64];
            for b in &next {
                assert_ne!(b.handle, 0);
                let i = ((b.va - USER_VA_START) / 4096) as usize;
                actual[i..i+(b.size/4096) as usize].fill(b.handle);
            }
            assert_eq!(actual, pages);
            for pair in next.windows(2) {
                assert!(pair[0].va + pair[0].size <= pair[1].va);
                assert!(pair[0].va + pair[0].size != pair[1].va || pair[0].handle != pair[1].handle);
            }
            old = next;
        }
    }
}
