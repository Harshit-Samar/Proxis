//! Content-defined chunking (FastCDC). Boundaries follow the content, so editing
//! a few bytes rewrites only the chunk they land in while its neighbours keep
//! their hashes. The gear table and masks are fixed constants -- part of the
//! on-disk contract, like a hash-function choice -- and must never change once
//! data exists, or dedup silently splits across the old and new eras.

use std::io::Read;

/// Smallest chunk. Below this the per-object bookkeeping dominates the data.
pub const MIN_SIZE: usize = 64 * 1024;
/// Target average chunk size. Kept modest so a small edit re-stores little and
/// a modified stream re-synchronizes with the original within a chunk or two.
pub const AVG_SIZE: usize = 256 * 1024;
/// Largest chunk. Bounds one fetch and the memory a single chunk occupies.
pub const MAX_SIZE: usize = 1024 * 1024;

const BITS: u32 = 18; // log2(AVG_SIZE)

/// Deterministic 256-entry gear table (SplitMix64 from a fixed seed).
const GEAR: [u64; 256] = build_gear();

const fn splitmix64(state: u64) -> (u64, u64) {
    let next = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
    let mut z = next;
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    z ^= z >> 31;
    (z, next)
}

const fn build_gear() -> [u64; 256] {
    let mut table = [0u64; 256];
    let mut state: u64 = 0x1F2C_3D4E_5A6B_7C8D;
    let mut i = 0;
    while i < 256 {
        let (value, next) = splitmix64(state);
        table[i] = value;
        state = next;
        i += 1;
    }
    table
}

/// A mask with `nbits` bits set in the high half of the word. The gear hash
/// shifts left each step, concentrating entropy in the high bits, so targeting
/// them makes a boundary depend on a wider content window.
const fn spread_mask(nbits: u32) -> u64 {
    let mut mask = 0u64;
    let step = if 64 / nbits == 0 { 1 } else { 64 / nbits };
    let mut i = 0;
    while i < nbits {
        mask |= 1u64 << (63 - i * step);
        i += 1;
    }
    mask
}

// Normalized chunking (FastCDC): a stricter mask below the average discourages
// early cuts; a looser one above it caps the maximum.
const MASK_STRICT: u64 = spread_mask(BITS + 2);
const MASK_LOOSE: u64 = spread_mask(BITS - 2);

/// Length of the next content-defined chunk within `buf`, clamped to
/// `[MIN_SIZE, MAX_SIZE]`.
pub fn cutpoint(buf: &[u8]) -> usize {
    let n = buf.len();
    if n <= MIN_SIZE {
        return n;
    }
    let mut fp: u64 = 0;
    let mut i = MIN_SIZE;

    let strict_limit = AVG_SIZE.min(n);
    while i < strict_limit {
        fp = (fp << 1).wrapping_add(GEAR[buf[i] as usize]);
        if fp & MASK_STRICT == 0 {
            return i;
        }
        i += 1;
    }
    let loose_limit = MAX_SIZE.min(n);
    while i < loose_limit {
        fp = (fp << 1).wrapping_add(GEAR[buf[i] as usize]);
        if fp & MASK_LOOSE == 0 {
            return i;
        }
        i += 1;
    }
    MAX_SIZE.min(n)
}

/// Streams content-defined chunks from a reader in bounded memory (never holds
/// more than ~2*MAX_SIZE), so a terabyte file chunks in constant space.
pub struct Chunker<R: Read> {
    reader: R,
    buf: Vec<u8>,
    eof: bool,
}

impl<R: Read> Chunker<R> {
    pub fn new(reader: R) -> Self {
        Self {
            reader,
            buf: Vec::new(),
            eof: false,
        }
    }

    fn fill(&mut self) -> std::io::Result<()> {
        let mut scratch = [0u8; 1 << 16];
        while !self.eof && self.buf.len() < MAX_SIZE * 2 {
            let read = self.reader.read(&mut scratch)?;
            if read == 0 {
                self.eof = true;
            } else {
                self.buf.extend_from_slice(&scratch[..read]);
            }
        }
        Ok(())
    }
}

impl<R: Read> Iterator for Chunker<R> {
    type Item = std::io::Result<Vec<u8>>;

    fn next(&mut self) -> Option<Self::Item> {
        if let Err(err) = self.fill() {
            return Some(Err(err));
        }
        if self.buf.is_empty() {
            return None;
        }
        let cut = if self.eof && self.buf.len() <= MAX_SIZE {
            self.buf.len()
        } else {
            cutpoint(&self.buf)
        };
        Some(Ok(self.buf.drain(..cut).collect()))
    }
}
